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
  assert.deepEqual(seen,[0,1,2,2,1,1])
  assert.deepEqual(t.viewport(false).runs,[0,3,...highlight])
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

function clipboard(t) {
  const rows=t.history.concat(t.page.lines)
  let text=''
  for(let i=0;i<rows.length;i++){
    const row=rows[i]
    if(i && (!row.wrapFrom || row.wrapFrom!==rows[i-1].wrapTo))text+='\n'
    text+=Array.from(row,c=>c??' ').join('')
  }
  return text.replace(/\n+$/,'')
}

test('reflow retains hard breaks, delayed wrap, styled graphemes and search across repeated resizes',()=>{
  const t=new Terminal({cols:12,rows:3})
  t.write('\x1b[32mab中e\u0301🐇\x1b[m\r\nabcdefghijkl')
  const before=t.viewport(true)
  assert.ok(t.page.pending)
  for(const width of [3,1,5,12]){
    t.resize(width,3)
    assert.equal(clipboard(t),'ab中é🐇\nabcdefghijkl')
    assert.equal(t.find('中é🐇'),1)
    assert.equal(t.find('🐇abc'),0)
    t.find('')
  }
  t.scroll(1e4)
  assert.deepEqual(t.viewport(true),before)
  assert.ok(t.page.pending)
  t.write('!')
  assert.deepEqual(t.lines(),['ab中é🐇','abcdefghijkl','!'])
})

test('preserve a cursor inside a wrapped command and a saved cursor across resize',()=>{
  const t=new Terminal({cols:14,rows:5})
  t.write('abc猫xyz12345\x1b[4D\x1b7\x1b[2D')
  t.resize(5,5)
  assert.deepEqual(t.cursor,{x:2,y:1,visible:true})
  t.resize(14,5)
  t.write('V\x1b8W')
  assert.equal(clipboard(t),'abc猫xyV1W345')
})

test('a scrolled viewport stays anchored to the same history line while the live prompt reflows',()=>{
  const t=new Terminal({cols:12,rows:3})
  t.write('before\r\ntarget-abcd\r\nthree\r\nfour\r\nabcdefghi')
  t.scroll(-18)
  assert.equal(t.lines()[0],'target-abcd')
  t.resize(6,3)
  assert.deepEqual(t.lines().slice(0,2),['target','-abcd'])
  t.resize(12,3)
  assert.equal(t.lines()[0],'target-abcd')
  t.scroll(1e4)
  assert.deepEqual(t.cursor,{x:9,y:2,visible:true})
})

test('alternate screen stays a grid while the primary and application modes survive two resizes',()=>{
  const input=[]
  const t=new Terminal({cols:12,rows:4,onData:s=>input.push(s)})
  t.write('abcdefghij\r\nk\r\nl\r\nm\r\nn\x1b[?1049h\x1b[?1;2004hSTATUS\r\nbody')
  t.resize(4,3)
  assert.deepEqual(t.lines(),['STAT','body',''])
  t.key('ArrowLeft')
  t.paste('xyz')
  assert.deepEqual(input,['\x1bOD','\x1b[200~xyz\x1b[201~'])
  t.resize(12,4)
  assert.deepEqual(t.lines(),['STAT','body','',''])
  t.write('\x1b[?1049l')
  assert.equal(clipboard(t),'abcdefghij\nk\nl\nm\nn')
  assert.deepEqual(t.cursor,{x:1,y:3,visible:true})
})

test('paired flags and ZWJ emoji never split across soft wraps or byte offsets',()=>{
  const t=new Terminal({cols:12,rows:4})
  t.write('a🇨')
  t.write('🇦👩‍💻b')
  assert.equal(t.cursor.x,6)
  t.resize(4,4)
  assert.deepEqual(t.lines(),['a🇨🇦','👩‍💻b','',''])
  assert.equal(t.visibleRows()[1].logicalByte,9)
  t.resize(12,4)
  assert.equal(t.cursor.x,6)
  assert.equal(t.viewport(false).text.trim(),'a🇨🇦👩‍💻b')
})

test('temporary clipping below a high cursor is reversible until a new VT write',()=>{
  const t=new Terminal({cols:20,rows:3})
  t.write('abcdefghijklmnop\r\nsecond\r\nthird\x1b[1;3H')
  t.resize(4,2)
  assert.deepEqual(t.lines(),['abcd','efgh'])
  assert.deepEqual(t.cursor,{x:2,y:0,visible:true})
  t.resize(20,3)
  assert.deepEqual(t.lines(),['abcdefghijklmnop','second','third'])
  assert.deepEqual(t.cursor,{x:2,y:0,visible:true})
  t.resize(4,2)
  t.write('\x1b[2J')
  t.resize(20,3)
  assert.deepEqual(t.lines(),['','',''])
})

test('ANSI decorations are independent of RGB, reset singly and survive wrap and cursor highlights',()=>{
  const t=new Terminal({cols:20,rows:1})
  t.write('\x1b[3mI\x1b[4mU\x1b[9;38;2;1;2;3mS\x1b[23;39mA\x1b[24mB\x1b[29mC')
  assert.deepEqual(t.viewport(false).runs,[
    0,1,0x09000000,-1,1,2,0x0b000000,-1,2,3,0x07010203,-1,3,4,0x0e000000,-1,4,5,0x0c000000,-1
  ])
  t.write('\x1b[3;4;9m\x1b[0mD')
  assert.equal(t.viewport(false).runs.length,20)
  t.resize(3,4)
  t.resize(20,1)
  t.write('\r')
  assert.equal(t.viewport(true).runs[2],0x01101015)
  t.find('S')
  assert.equal(t.viewport(false).runs[10],0x07101015)
})

test('OSC 8 links bind to visible UTF-8 cells, not escape text, through SGR, soft wraps, resize and alternate screens',()=>{
  const t=new Terminal({cols:4,rows:3,onData(){assert.fail('no automatic action')}})
  const url='https://example.org/a;b'
  for(const byte of new TextEncoder().encode('é\x1b]8;id=abc;'+url+'\x1b\\中\x1b[0mXYZ\x1b]8;;\x07Z'))t.write(Uint8Array.of(byte))
  const links=()=>t.viewport(false).links?.map(({start,end,url})=>[start,end,url])
  assert.equal(t.viewport(false).text,'é中X\nYZZ\n')
  assert.deepEqual(links(),[[2,6,url],[7,9,url]])
  t.resize(20,3)
  assert.deepEqual(links(),[[2,8,url]])
  t.write('\x1b[?1049hother')
  assert.equal(links(),undefined)
  t.write('\x1b[?1049l')
  assert.deepEqual(links(),[[2,8,url]])
  t.write('\r\x1b[2K')
  assert.equal(links(),undefined)
  t.write('\x9d8;;https://example.org\x9c\x1b[8mhidden\x1b[0m\x9d8;;\x9c')
  assert.equal(links(),undefined)
})
test('invalid and excessive link targets never activate or expose unsafe destinations',()=>{
  for(const url of ['file:///tmp/example','javascript:alert(1)','data:text/html,test','https://user:password@example.org','https://x.org/\u202efoo','https://x.org/\\foo','https://x.org/'+ 'a'.repeat(8500)]){
    const t=new Terminal({rows:1})
    t.write('\x1b]8;;'+url+'\x07label\x1b]8;;\x07')
    assert.equal(t.viewport(false).text,'label')
    assert.equal(t.viewport(false).links[0].url,undefined)
  }
  const t=new Terminal({cols:80,rows:12})
  for(let i=0;i<600;i++)t.write('\x1b]8;;https://example.org/'+i+'\x07x')
  assert.ok(t.linkTargets.size<=512)
  assert.equal(t.viewport(false).links[0].url,undefined)
})

test('terminal input matches the native PTY key and paste contract',()=>{
  const sent=[]
  const t=new Terminal({onData:text=>sent.push(text)})
  assert.equal(t.key('ß',{ctrlKey:true}),false)
  t.key('2',{ctrlKey:true})
  t.key('c',{ctrlKey:true,altKey:true})
  t.key('Enter',{altKey:true})
  t.key('Tab',{altKey:true})
  t.write('\x1b[?1h')
  t.key('Home',{shiftKey:true,ctrlKey:true})
  t.key('PageUp',{shiftKey:true,ctrlKey:true})
  const raw='é猫\r\n🐇\rß\n\0\x1b[201~\x9b201~'
  t.paste(raw)
  t.write('\x1b[?2004h')
  t.paste(raw)
  assert.deepEqual(sent,['\0','\x1b\x03','\x1b\r','\x1b\t','\x1b[1;6H','\x1b[5;6~',
    'é猫\r🐇\rß\r[201~201~','\x1b[200~é猫\n🐇\nß\n[201~201~\x1b[201~'])
})
