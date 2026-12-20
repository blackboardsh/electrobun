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

const highlight = [0x101015,0xffad58]

test('find centers history, cycles newest first and clears without moving', () => {
  const t = new Terminal({rows:3})
  assert.deepEqual([t.searchCount,t.searchIndex],[0,0])
  t.write('one\r\ntwo\r\nHiT\r\nfour\r\nhit HIT\r\nsix\r\nseven')
  t.find('hit')
  assert.deepEqual([t.searchCount,t.searchIndex,t.offset],[3,0,1])
  assert.deepEqual(t.viewport(false).runs,[9,12,...highlight])
  t.find('hit',4)
  assert.equal(t.searchIndex,1)
  assert.deepEqual(t.viewport(false).runs,[5,8,...highlight])
  t.find('hit',-1)
  assert.equal(t.searchIndex,2)
  assert.deepEqual(t.lines(),['two','HiT','four'])
  t.scroll(-18)
  assert.deepEqual(t.viewport(false).runs,[8,11,...highlight])
  t.find('')
  assert.deepEqual([t.searchCount,t.searchIndex,t.offset],[0,0,4])
  assert.deepEqual(t.viewport(false).runs,[])
})

test('literal Unicode search maps wide and combining cells to UTF-8 color ranges', () => {
  const t = new Terminal({rows:1})
  t.write('🐇\x1b[31mÉ中e\u0301.*[\\]\x1b[m\r\x1b[3G')
  t.find('é中E\u0301.*[\\]')
  assert.equal(t.searchCount,1)
  assert.deepEqual(t.viewport(true).runs,[4,17,...highlight])
  t.find('')
  assert.deepEqual(t.viewport(false).runs,[4,17,0xe06c75,-1])
})

test('soft wraps span history but explicit line breaks and replacement rows block matches', () => {
  const t = new Terminal({cols:3,rows:3})
  t.write('abcdefghi\r\njkl')
  t.find('cdefg')
  assert.deepEqual(t.viewport(false).runs,[2,3,...highlight,4,7,...highlight,8,9,...highlight])
  t.find('ijk')
  assert.equal(t.searchCount,0)
  t.find('cde')
  t.write('\x1b[H\x1b[2Kdef')
  assert.equal(t.searchCount,0)
})

test('concealed text is excluded and alternate buffer searches stay isolated', () => {
  const t = new Terminal({rows:1})
  t.write('word\r\na\x1b[8mword中\x1b[28mb')
  t.find('ab')
  assert.equal(t.searchCount,0)
  t.find('word')
  assert.deepEqual([t.searchCount,t.offset],[1,1])
  t.write('\x1b[?1049h')
  assert.deepEqual([t.searchCount,t.offset],[0,0])
  t.write('word WORD')
  assert.equal(t.searchCount,2)
  t.write('\x1b[?1049l')
  assert.deepEqual([t.searchCount,t.offset],[1,1])
})

test('open search updates before notification on writes, history eviction and resize', () => {
  const seen = []
  const t = new Terminal({rows:1,scrollback:1,onChange:s=>seen.push(s.searchCount)})
  t.find('中')
  for (const b of new TextEncoder().encode('中')) t.write(Uint8Array.of(b))
  t.write('\r\nx中')
  t.find('中',1)
  t.write('\r\ny')
  assert.deepEqual([t.searchIndex,t.offset],[0,1])
  t.resize(1,1)
  assert.deepEqual(seen,[0,1,2,2,1,0])
  assert.deepEqual(t.viewport(false).runs,[])
  t.find('')
  t.refreshSearch = () => assert.fail('closed search rescanned')
  t.write('more')
  t.resize(2,2)
})

test('concealed wide cells do not shift the next visible hit', () => {
  const t = new Terminal({rows:1})
  t.write('\x1b[8m中\x1b[28mabc')
  t.find('b')
  assert.deepEqual(t.viewport(false),{text:' abc',runs:[2,3,...highlight]})
})

test('palette changes restyle existing ANSI cells without altering explicit RGB or another terminal', () => {
  const first = new Terminal({cols:8, rows:1})
  const other = new Terminal({cols:8, rows:1})
  const log = '\x1b[31;44mA\x1b[1mB\x1b[0;38;2;3;4;5mC'
  first.write(log+'\r\nnext')
  other.write(log)
  const original = other.viewport(false)
  const colors = Array.from({length:16}, (_,i) => 0x101010+i)
  first.setPalette(colors)
  colors[1] = 0
  first.scroll(-18)
  assert.deepEqual(first.viewport(false), {text:'ABC',runs:[0,1,0x101011,0x101014,1,2,0x101019,0x101014,2,3,0x030405,-1]})
  assert.deepEqual(other.viewport(false),original)
  assert.throws(()=>first.setPalette([0]),TypeError)
  assert.throws(()=>first.setPalette(Array(16).fill(-1)),TypeError)
  first.reset()
  first.write(log)
  assert.equal(first.viewport(false).runs[2],0x101011)
})
