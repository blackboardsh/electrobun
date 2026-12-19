import { Terminal, terminalView } from './terminal.js'
import assert from 'node:assert/strict'
import test from 'node:test'

test('UTF-8 and control sequences split across PTY reads', () => {
  const t = new Terminal({cols:10, rows:2})
  for (const b of new TextEncoder().encode('a\x1b[32m🐇中e\u0301\x1b[0m')) t.write(Uint8Array.of(b))
  assert.deepEqual(t.lines(), ['a🐇中é',''])
  assert.deepEqual(t.cursor,{x:6,y:0,visible:true})
  t.write('\x1b[2G!\x1b[?25l')
  assert.equal(t.lines()[0],'a! 中é')
  assert.equal(t.cursor.visible,false)
})

test('shell line editing, progress updates, saved cursor and device status', () => {
  const replies = []
  const t = new Terminal({cols:16,rows:2,onData:s => replies.push(s)})
  t.write('50% done\r100%\x1b[K\r\n$ helo\x1b[D\x1b[@l')
  assert.deepEqual(t.lines(),['100%','$ hello'])
  t.write('\x1b7\x1b[1;1H\x1b[2K\x1b8\x1b[6n\x1b[P')
  assert.deepEqual(replies,['\x1b[2;7R'])
  assert.deepEqual(t.lines(),['','$ hell'])
})

test('delayed wrapping, fractional wheel movement and bounded scrollback', () => {
  const t = new Terminal({cols:3,rows:2,lineHeight:10,scrollback:2})
  t.write('abcdef')
  assert.deepEqual(t.lines(),['abc','def'])
  t.write('ghijklmno')
  assert.deepEqual(t.lines(),['jkl','mno'])
  t.scroll(-5)
  assert.equal(t.lines()[0],'jkl')
  t.scroll(-5)
  assert.equal(t.lines()[0],'ghi')
  t.scroll(-100)
  assert.deepEqual(t.lines(),['def','ghi'])
  t.write('pqr')
  assert.deepEqual(t.lines(),['ghi','jkl'])
  t.key('Enter')
  assert.deepEqual(t.lines(),['mno','pqr'])
})

test('alternate screen confines scrolling, restores primary across resize', () => {
  const t = new Terminal({cols:6,rows:4})
  t.write('start\x1b[?1049hhead\r\nA\r\nB\r\nfoot\x1b[2;3r\x1b[3;1H\nC')
  assert.deepEqual(t.lines(),['head','B','C','foot'])
  t.resize(5,3)
  t.write('\x1b[?1049l')
  assert.deepEqual(t.lines(),['start','',''])
  t.write('\r\nnext\r\nthird')
  t.resize(5,2)
  assert.deepEqual(t.lines(),['next','third'])
  t.resize(5,3)
  assert.deepEqual(t.lines(),['start','next','third'])
})

test('keys and mode-aware paste, including embedded bracketed paste terminator', () => {
  const data = []
  const t = new Terminal({onData:s=>data.push(s)})
  assert.equal(t.key('F13'),false)
  assert.equal(t.key('v',{metaKey:true}),false)
  t.key('c',{ctrlKey:true})
  t.key('ArrowLeft',{ctrlKey:true})
  t.key('ArrowUp')
  t.key('b',{altKey:true})
  t.key('Tab',{shiftKey:true})
  t.paste('a\r\nb')
  t.write('\x1b[?1;2004h')
  t.key('ArrowUp')
  t.paste('a\nb\x1b[201~')
  assert.deepEqual(data,['\x03','\x1b[1;5D','\x1b[A','\x1bb','\x1b[Z','a\rb','\x1bOA','\x1b[200~a\nb[201~\x1b[201~'])
})

test('untrusted escape payloads never reach host or screen', () => {
  const t = new Terminal({rows:1,onData:()=>assert.fail('unexpected reply')})
  t.write('ok\x1b]52;c;'+ 'a'.repeat(50000))
  t.write('\x1b')
  t.write('\\\x1bPignored\x1b\\\x1b[' + '9'.repeat(100000) + 'A!')
  assert.deepEqual(t.lines(),['ok!'])
  t.resize(1e9,1e9)
  assert.equal(t.lines().length,256)
  assert.equal(t.cols,512)
})

test('viewport uses UTF-8 ranges for color and draws the cursor without replacing a glyph',()=>{
  const t=new Terminal({cols:16,rows:2})
  t.write('\x1b[38;2;10;20;30mα🐇\x1b[0mX\x1b[D')
  assert.deepEqual(t.viewport(true),{text:'α🐇X\n',runs:[0,6,0x0a141e,-1,6,7,0x101015,0xf0f0f4]})
  assert.deepEqual(t.viewport(false).runs,[0,6,0x0a141e,-1])
  t.write('\r\x1b[2P\x1b[2K\x1b[48;5;196;7mhi')
  assert.deepEqual(t.viewport(false).runs,[0,2,0xff0000,0xdbdbdf])
})

test('scrolled rows and alternate pages preserve independent styles',()=>{
  const t=new Terminal({cols:12,rows:2})
  t.write('\x1b[31mred\x1b[m\r\nb\r\nc')
  t.scroll(-18)
  assert.deepEqual(t.viewport(false).runs,[0,3,0xe06c75,-1])
  t.write('\x1b[?1049h\x1b[32mok\x1b[?1049l')
  t.write('d')
  assert.deepEqual(t.viewport(false).runs,[])
})

test('hover and selection frames do not re-upload a stationary viewport',()=>{
  const view=terminalView('screen')
  let uploads=0
  const host={viewport(){uploads++}}
  view.render(host,true)
  view.render(host,true)
  assert.equal(uploads,1)
  view.terminal.write('abc')
  view.render(host,true)
  view.render(host,false)
  view.terminal.reset()
  view.render(host,false)
  assert.equal(uploads,4)
})
