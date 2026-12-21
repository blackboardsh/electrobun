// VT screen. No host permissions or renderer dependencies. Output is
// untrusted text. Only bounded OSC 8 link metadata is retained.
const ESC = '\x1b', CSI = ESC + '['
const clamp = (n, min, max) => Math.min(max, Math.max(min, n))
const blank = () => []
const cursorKeys = new Map(Object.entries({
  ArrowUp:'A', ArrowDown:'B', ArrowRight:'C', ArrowLeft:'D', Home:'H', End:'F',
}))
const tildeKeys = new Map(Object.entries({
  Insert:2, Delete:3, PageUp:5, PageDown:6, F5:15, F6:17, F7:18, F8:19,
  F9:20, F10:21, F11:23, F12:24,
}))
const controlKeys = new Map(Object.entries({
  Enter:'\r', Tab:'\t', Backspace:'\x7f', Escape:ESC,
}))
function dimension(n, max) {
  if (!Number.isFinite(n)) throw new TypeError('Expected finite terminal size')
  return clamp(Math.floor(n), 1, max)
}

function wide(c) {
  const n = c.codePointAt(0)
  return (n >= 0x1100 && n <= 0x115f) || (n >= 0x2e80 && n <= 0xa4cf) ||
    (n >= 0xac00 && n <= 0xd7a3) || (n >= 0xf900 && n <= 0xfaff) ||
    (n >= 0xff01 && n <= 0xff60) || (n >= 0x20000 && n <= 0x3fffd) ||
    /\p{Emoji_Presentation}/u.test(c)
}

// A double-width character occupies two cells, the second marked by ''.
function splitWide(line, x) {
  if (x > 0 && line[x] === '') line[x-1] = line[x] = ' '
}

const palette=[0x25252d,0xe06c75,0x98c379,0xe5c07b,0x61afef,0xc678dd,0x56b6c2,0xabb2bf,
  0x707784,0xff858d,0xb5e890,0xffd98c,0x85caff,0xe294fb,0x78d5de,0xffffff]
function indexed(n,colors) {
  if(n<16)return colors[n]
  if(n>=232)return (8+10*(n-232))*0x010101
  const v=[0,95,135,175,215,255]
  n-=16
  return v[Math.floor(n/36)]<<16|v[Math.floor(n/6)%6]<<8|v[n%6]
}
const defaults={fg:-1,bg:-1,bold:false,inverse:false,hidden:false,italic:false,underline:false,strike:false}
const blockedLink=Symbol()
export function terminalURL(raw) {
  if(typeof raw!=='string' || raw.length>8192 ||
    !/^https?:\/\/[^/?#@]+(?:[/?#]|$)/i.test(raw) ||
    /[\s\\\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/u.test(raw))return
  try{
    const url=new URL(raw)
    if(!url.username && !url.password && url.hostname &&
      (url.protocol==='https:' || url.protocol==='http:'))return url.href
  }catch{}
}
function penAfter(old,args){
  const p={...old}
  for(let i=0;i<args.length;i++){
    const n=args[i]
    if(n===0)Object.assign(p,defaults)
    else if(n===1||n===22)p.bold=n===1
    else if(n===3||n===23)p.italic=n===3
    else if(n===4||n===21||n===24)p.underline=n!==24
    else if(n===9||n===29)p.strike=n===9
    else if(n===7||n===27)p.inverse=n===7
    else if(n===8||n===28)p.hidden=n===8
    else if(n===39)p.fg=-1
    else if(n===49)p.bg=-1
    else if(n>=30&&n<=37)p.fg=n-30
    else if(n>=90&&n<=97)p.fg=n-82
    else if(n>=40&&n<=47)p.bg=n-40
    else if(n>=100&&n<=107)p.bg=n-92
    else if(n===38||n===48){
      const target=n===38?'fg':'bg',kind=args[++i]
      if(kind===5&&args[i+1]<=255)p[target]=args[++i]
      else if(kind===2&&args[i+1]<=255&&args[i+2]<=255&&args[i+3]<=255)
        p[target]=0x1000000|(args[++i]<<16)|(args[++i]<<8)|args[++i]
      else break
    }
  }
  return p
}
function color(n,bold,colors){
  return n<0?-1:n>=0x1000000?n&0xffffff:indexed(bold&&n<8?n+8:n,colors)
}
function utf8Length(s){
  let n=0
  for(const c of s){
    const cp=c.codePointAt(0)
    n+=cp<128?1:cp<2048?2:cp<65536?3:4
  }
  return n
}

export class Terminal {
  constructor({cols = 80, rows = 24, onData = () => {}, onChange = () => {},
    lineHeight = 18, scrollback = 2000} = {}) {
    this.cols = dimension(cols, 512)
    this.rows = dimension(rows, 256)
    this.lineHeight = dimension(lineHeight, 512)
    this.scrollback = clamp(Math.floor(scrollback) || 0, 0, 10000)
    this.palette = palette
    this.onData = onData
    this.revision = 0
    this.onChange = onChange
    this.decoder = new TextDecoder()
    this.searchQuery = ''
    this.reset()
  }

  // Pens keep ANSI indices. Theme changes also recolor retained scrollback.
  setPalette(colors) {
    if (!colors || colors.length !== 16) throw new TypeError('Expected 16 ANSI colors')
    const next = Array.from(colors)
    if (next.length !== 16 || next.some(n => !Number.isInteger(n) || n < 0 || n > 0xffffff))
      throw new TypeError('Expected 16 RGB integers')
    if (next.every((n,i) => n === this.palette[i])) return
    this.palette = next
    this.changed()
  }

  changed() {
    this.revision++
    this.onChange(this)
  }

  screen() {
    return {lines:Array.from({length:this.rows}, blank), x:0, y:0, top:0,
      bottom:this.rows-1, pending:false, saved:[0,0]}
  }

  reset() {
    this.revision++
    this.searchCount = this.searchIndex = 0
    this.highlight = null
    this.pen=defaults
    this.linkTargets=new Map()
    this.linkSize=0
    this.osc=null
    this.page = this.screen()
    this.normal = null
    this.history = []
    this.offset = this.pixels = 0
    this.state = this.params = ''
    this.wrap = this.visible = true
    this.application = this.bracketed = this.insert = this.origin = false
  }

  get cursor() {
    const {x,y} = this.page
    return {x, y:y+this.offset, visible:this.visible && y+this.offset < this.rows}
  }

  visibleRows() {
    const first = this.history.length - this.offset
    const visible = this.normal ? this.page.lines :
      this.history.slice(first, first + this.rows).concat(this.page.lines.slice(0, Math.max(0,this.rows-this.offset)))
    return visible
  }

  // Index from the newest match. An explicit find recenters the viewport.
  find(query, index = 0) {
    this.searchQuery = query
    this.searchIndex = Number.isFinite(index) ? Math.trunc(index) : 0
    this.refreshSearch()
    this.changed()
    return this.searchCount
  }

  refreshSearch() {
    const query = this.searchQuery
    const index = this.searchIndex
    this.highlight = null
    this.searchCount = this.searchIndex = 0
    if (!query || /[\0\r\n]/.test(query)) return

    // Match UTF-16 offsets, retaining row boundaries so scrolling and UTF-8
    // rendering need only inspect the selected range. NUL blocks concealed text.
    const rows = this.normal ? this.page.lines : this.history.concat(this.page.lines)
    const starts = []
    let text = ''
    for (let i=0; i<rows.length; i++) {
      const row = rows[i]
      if (i && (!row.wrapFrom || row.wrapFrom !== rows[i-1].wrapTo)) text += '\n'
      starts.push(text.length)
      for (let x=0; x<row.length; x++) {
        if (row[x] === '') continue
        text += row.pens?.[x]?.hidden ? '\0' : row[x] ?? ' '
      }
    }
    const pattern = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g,'\\$&'), 'giu')
    const hits = []
    let match
    while ((match = pattern.exec(text))) hits.push(match.index)
    const count = this.searchCount = hits.length
    if (!count) return
    this.searchIndex = ((index % count) + count) % count
    const start = hits[count-1-this.searchIndex], end = start + query.length
    let first = rows.length-1
    while (starts[first] > start) first--
    this.highlight = new Map()
    for (let i=first; i<rows.length && starts[i]<end; i++)
      this.highlight.set(rows[i], [start-starts[i], end-starts[i]])
    this.offset = clamp(rows.length-this.rows-first+Math.floor(this.rows/2), 0, rows.length-this.rows)
    this.pixels = 0
  }

  viewport(focused) {
    const rows=this.visibleRows(),cursor=this.cursor
    let text='',bytes=0
    const runs=[],links=[]
    for(let y=0;y<rows.length;y++){
      if(y){text+='\n';bytes++}
      const row=rows[y]
      const hit = this.highlight?.get(row)
      let position = 0
      const caret=focused&&cursor.visible&&cursor.y===y?cursor.x:-1
      for(let x=0;x<Math.max(row.length,caret+1);x++){
        if(row[x]==='')continue
        const pen=row.pens?.[x]||defaults
        let fg=color(pen.fg,pen.bold,this.palette),bg=color(pen.bg,false,this.palette)
        if(pen.inverse)[fg,bg]=[bg<0?0x101015:bg,fg<0?0xdbdbdf:fg]
        if(x===caret){fg=0x101015;bg=0xf0f0f4}
        const c=pen.hidden?' ':row[x]??' '
        if (hit && x < row.length && position < hit[1] && position+c.length > hit[0]) {
          fg=0x101015
          bg=0xffad58
        }
        position+=c.length
        const start=bytes
        text+=c
        bytes+=c.length===1&&c.charCodeAt(0)<128?1:utf8Length(c)
        let linked=false
        if(pen.link && !pen.hidden && row[x]!=null){
          const target=this.linkTargets.get(pen.link)
          linked=!!target
          const last=links.at(-1)
          if(last && last.end===start && last.id===pen.link)last.end=bytes
          else links.push({start,end:bytes,id:pen.link,url:target})
        }
        // setTextViewport uses the high byte to carry decoration flags.
        const style=pen.hidden?0:(pen.italic?1:0)|(pen.underline||linked?2:0)|(pen.strike?4:0)
        if(style)fg=(style<<24)|(fg<0?0x08000000:fg)
        if(fg<0&&bg<0)continue
        const last=runs.length
        if(last&&runs[last-3]===start&&runs[last-2]===fg&&runs[last-1]===bg)runs[last-3]=bytes
        else runs.push(start,bytes,fg,bg)
      }
    }
    return links.length?{text,runs,links}:{text,runs}
  }

  lines() {
    return this.visibleRows().map(line => Array.from(line, c => c ?? ' ').join('').replace(/ +$/, ''))
  }

  scroll(deltaPixels) {
    if (this.normal || !Number.isFinite(deltaPixels)) return
    this.pixels += deltaPixels
    const delta = Math.trunc(this.pixels / this.lineHeight)
    this.pixels %= this.lineHeight
    const next = clamp(this.offset - delta, 0, this.history.length)
    if (next !== this.offset) {
      this.offset = next
      this.changed()
    }
  }

  remember(line) {
    if (!this.scrollback) return
    this.history.push(line)
    if (this.offset) this.offset++
    this.trimHistory()
  }

  trimHistory() {
    // Bound total retained cells even on wide consoles.
    const limit = Math.min(this.scrollback, Math.floor(524288 / this.cols))
    if (this.history.length > limit) this.history.splice(0, this.history.length - limit)
    this.offset = Math.min(this.offset, this.history.length)
  }

  resize(cols, rows) {
    cols = dimension(cols, 512)
    rows = dimension(rows, 256)
    if (cols === this.cols && rows === this.rows) return
    const oldCols=this.cols
    this.cols = cols
    this.rows = rows
    this.reflow(this.normal ?? this.page,oldCols)
    if (this.normal) {
      // The alternate screen is a fixed grid. Fullscreen clients redraw in
      // response to SIGWINCH. Their old rows never enter shell history.
      const p=this.page
      p.lines.length=Math.min(rows,p.lines.length)
      for (const line of p.lines) {
        if (line.length>cols) {
          splitWide(line,cols)
          line.length=cols
          if(line.pens)line.pens.length=cols
        }
      }
      while (p.lines.length<rows)p.lines.push(blank())
      p.saved=[Math.min(p.saved[0],cols-1),Math.min(p.saved[1],rows-1)]
      p.x=Math.min(p.x,cols-1)
      p.y=Math.min(p.y,rows-1)
      p.pending=p.pending && oldCols===cols
      p.top=0
      p.bottom=rows-1
    }
    if (this.searchQuery) this.refreshSearch()
    this.changed()
  }

  // Repartition the primary buffer at cell boundaries, including soft lines
  // crossing the history/screen boundary. Mark each row with the byte offset
  // in its logical line so a renderer can relocate a UTF-8 selection.
  reflow(p,oldCols) {
    const {cols,rows}=this
    const base=this.history.length, top=base-this.offset
    const source=this.history.concat(p.lines,p.clipped??[])
    const cursorRow=base+p.y,savedRow=base+p.saved[1]
    while(source.length>cursorRow+1 && !source.at(-1).length)source.pop()
    const out=[]
    const limit=rows+Math.min(this.scrollback,Math.floor(524288/cols))
    let dropped=0,anchor=0,cursor,saved
    const append=line=>{
      out.push(line)
      // A single very wide scrollback resized to one column must not retain
      // a separate array for every character in the old buffer.
      if(out.length>limit+256){
        // Never evict the cursor itself if a large block below it reflows.
        if(cursor && cursor[1]-dropped<256)out.pop()
        else{
          out.splice(0,256)
          dropped+=256
        }
      }
    }
    let line,origin,bytes
    const wrap=()=>{
      const next=blank()
      line.wrapTo=next.wrapFrom=Symbol()
      line=next
      line.logicalId=origin
      line.logicalByte=bytes
      append(line)
    }
    const point=(x,pending=false)=>[x,dropped+out.length-1,pending]
    for(let i=0;i<source.length;i++){
      const old=source[i]
      const continuation=i>0 && old.wrapFrom && old.wrapFrom===source[i-1].wrapTo
      const more=old.wrapTo && old.wrapTo===source[i+1]?.wrapFrom
      const x=i===cursorRow?p.x+(p.pending?1:0):-1
      const sx=i===savedRow?p.saved[0]:-1
      // Keep untouched rows by identity. Avoid scanning the common case of
      // thousands of short hard lines during an interactive resize.
      if(oldCols===cols || (!continuation && !more && old.length<=cols &&
        x<cols && sx<cols && oldCols>1)){
        append(old)
        if(i===top)anchor=dropped+out.length-1
        if(x>=0)cursor=point(Math.min(x,cols-1),x===cols)
        if(sx>=0)saved=point(sx)
        continue
      }
      if(!continuation){
        origin=old.logicalId??Symbol()
        bytes=old.logicalByte??0
        line=blank()
        line.logicalId=origin
        line.logicalByte=bytes
        append(line)
      }
      old.logicalId=origin
      old.logicalByte=bytes
      if(i===top)anchor=dropped+out.length-1
      for(let j=0;j<old.length;j++){
        if(old[j]==='')continue
        const c=old[j]??' ',pen=old.pens?.[j]
        const double=old[j+1]==='' || (oldCols===1 && wide(c))
        const width=cols>1 && double?2:1
        if(line.length+width>cols)wrap()
        if(!j && i===top)anchor=dropped+out.length-1
        if(x===j || (double && x===j+1 && x<old.length))cursor=point(line.length)
        if(sx===j || (double && sx===j+1 && sx<old.length))saved=point(line.length)
        if(pen && pen!==defaults){
          line.pens??=[]
          line.pens[line.length]=pen
          if(width===2)line.pens[line.length+1]=pen
        }
        line.push(c)
        if(width===2)line.push('')
        bytes+=pen?.hidden?1:utf8Length(c)
      }
      if(x>=old.length){
        const col=line.length+x-old.length
        cursor=point(Math.min(col,cols-1),col===cols && x===old.length)
      }
      if(sx>=old.length)saved=point(Math.min(cols-1,line.length+sx-old.length))
    }
    const start=Math.max(0,Math.min(out.length-rows,cursor[1]-dropped))
    this.history=out.slice(0,start)
    p.lines=out.slice(start,start+rows)
    // A drag can temporarily make the area below the cursor too small.
    // Keep a bounded tail for the next resize, until the first VT write.
    p.clipped=out.length>start+rows?out.slice(start+rows,limit):null
    while(p.lines.length<rows)p.lines.push(blank())
    p.x=cursor[0]
    p.y=clamp(cursor[1]-dropped-start,0,rows-1)
    p.pending=cursor[2]
    p.saved=saved?[saved[0],clamp(saved[1]-dropped-start,0,rows-1)]:[0,0]
    p.top=0
    p.bottom=rows-1
    if(this.offset)this.offset=clamp(start+dropped-anchor,0,start)
    this.trimHistory()
  }

  move(x, y) {
    const p = this.page
    p.x = clamp(x,0,this.cols-1)
    p.y = clamp(y,this.origin ? p.top : 0,this.origin ? p.bottom : this.rows-1)
    p.pending = false
  }

  shiftRows(top, up, count = 1) {
    const p = this.page
    count = Math.min(count,p.bottom-top+1)
    if (count <= 0) return
    const removed = p.lines.splice(up ? top : p.bottom-count+1,count)
    if (up && !this.normal && !top && p.bottom === this.rows-1)
      for (const line of removed) this.remember(line)
    p.lines.splice(up ? p.bottom-count+1 : top,0,...Array.from({length:count},blank))
  }

  index(up = false) {
    const p = this.page
    if (p.y === (up ? p.top : p.bottom)) this.shiftRows(p.top,!up)
    else this.move(p.x,p.y+(up ? -1 : 1))
    p.pending = false
  }

  print(c) {
    const p = this.page
    const row = p.lines[p.y]
    let prev = p.pending ? p.x : p.x-1
    if (row[prev] === '') prev--
    // Regional indicators form flag pairs even across two PTY reads.
    // A pair occupies one wide cell, like a ZWJ emoji sequence.
    const flagPair=/^\p{Regional_Indicator}$/u.test(c) && /^\p{Regional_Indicator}$/u.test(row[prev]??'')
    if (flagPair || /^[\p{Mark}\u200d\u{1f3fb}-\u{1f3ff}]$/u.test(c) || row[prev]?.endsWith('\u200d')) {
      if (row[prev] && row[prev].length < 24) row[prev] += c
      return
    }
    let width = this.cols > 1 && wide(c) ? 2 : 1
    if (this.wrap && (p.pending || p.x+width > this.cols)) {
      p.x = 0
      this.index()
      // A shared marker avoids retaining evicted rows or joining unrelated
      // lines after screen edits insert or remove a row.
      if (p.lines[p.y] !== row) row.wrapTo = p.lines[p.y].wrapFrom = Symbol()
    }
    if (p.x + width > this.cols) width = 1
    const line = p.lines[p.y]
    splitWide(line,p.x)
    if (this.insert) this.edit('@',width)
    splitWide(line,p.x+width)
    if(this.pen!==defaults||line.pens){
      line.pens??=[]
      line.pens[p.x]=this.pen
      if(width===2)line.pens[p.x+1]=this.pen
    }
    line[p.x] = c
    if (width === 2) line[p.x+1] = ''
    p.pending = p.x+width === this.cols
    p.x = Math.min(this.cols-1,p.x+width)
  }

  edit(op,count) {
    const {x,y,lines} = this.page
    const row = lines[y]
    count = Math.min(count,this.cols-x)
    splitWide(row,x)
    if (op === '@') {
      if (x >= row.length) return
      row.splice(x,0,...Array(count).fill(' '))
      if(row.pens){
        row.pens.length=row.length-count
        row.pens.splice(x,0,...Array(count).fill(defaults))
        row.pens.length=Math.min(row.pens.length,this.cols)
      }
      splitWide(row,this.cols)
      row.length = Math.min(row.length,this.cols)
    } else {
      splitWide(row,x+count)
      if(row.pens){
        if(op==='P')row.pens.splice(x,count)
        else row.pens.fill(defaults,x,x+count)
      }
      if (op === 'P') row.splice(x,count)
      else row.fill(' ',x,x+count)
    }
  }

  mode(privateMode, id, enabled) {
    if (!privateMode) {
      if (id === 4) this.insert = enabled
    } else if (id === 1) this.application = enabled
    else if (id === 6) {
      this.origin = enabled
      this.move(0,enabled ? this.page.top : 0)
    } else if (id === 7) this.wrap = enabled
    else if (id === 25) this.visible = enabled
    else if (id === 2004) this.bracketed = enabled
    else if ([47,1047,1049].includes(id)) {
      if (enabled && !this.normal) {
        this.savedPen=this.pen
        this.normal = this.page
        this.page = this.screen()
      } else if (!enabled && this.normal) {
        this.pen=this.savedPen
        this.page = this.normal
        this.normal = null
      }
      this.offset = this.pixels = 0
    }
  }

  csi(op) {
    const priv = this.params.startsWith('?')
    const params = this.params.slice(priv ? 1 : 0)
    if (!/^[\d;]*$/.test(params)) return
    const args = params.split(';').map(s => Math.min(Number(s),65535))
    const [a,b] = args, n = a || 1
    const p = this.page, {x,y,lines} = p
    if (op === 'h' || op === 'l') {
      for (const id of args) this.mode(priv,id,op === 'h')
      return
    }
    if (priv) return
    if(op==='m'){this.pen=penAfter(this.pen,args);return}
    const origin = this.origin ? p.top : 0
    switch (op) {
      case 'H': case 'f': this.move((b || 1)-1,origin+n-1); break
      case 'G': case '`': this.move(n-1,y); break
      case 'd': this.move(x,origin+n-1); break
      case 'A': case 'F': this.move(op === 'F' ? 0 : x,y-n); break
      case 'B': case 'E': this.move(op === 'E' ? 0 : x,y+n); break
      case 'C': case 'a': this.move(x+n,y); break
      case 'D': this.move(x-n,y); break
      case 's': p.saved = [x,y]; break
      case 'u': this.move(...p.saved); break
      case 'J':
        if (a === 0 || a === 1) {
          for (let i=a ? 0 : y+1; i<(a ? y : this.rows); i++) lines[i] = blank()
        } else if (a === 2) p.lines = Array.from({length:this.rows},blank)
        else if (a === 3) { this.history.length = 0; this.offset = 0 }
        if (a > 1) break
        // fall through to erase the partial cursor line
      case 'K':
        if (a === 0) this.edit('X',this.cols)
        if (a === 1) { splitWide(lines[y],x+1); lines[y].fill(' ',0,x+1); lines[y].pens?.fill(defaults,0,x+1) }
        if (a === 2) lines[y] = blank()
        p.pending = false
        break
      case 'P': case 'X': case '@': this.edit(op,n); break
      case 'L': case 'M': if (y >= p.top) this.shiftRows(y,op === 'M',n); break
      case 'S': case 'T': this.shiftRows(p.top,op === 'S',n); break
      case 'r': {
        const bottom = (b || this.rows)-1
        if (n-1 < bottom && bottom < this.rows) {
          p.top = n-1
          p.bottom = bottom
          this.move(0,this.origin ? p.top : 0)
        }
        break
      }
      case 'n':
        if (a === 6) this.onData(CSI+(y+1)+';'+(x+1)+'R')
        if (a === 5) this.onData(CSI+'0n')
        break
      case 'c': if (!a) this.onData(CSI+'?1;2c'); break
    }
  }

  finishLink() {
    const payload=this.osc
    this.osc=null
    if(!payload?.startsWith('8;'))return
    const sep=payload.indexOf(';',2)
    const raw=sep<0?null:payload.slice(sep+1)
    let link=raw===''?null:blockedLink
    const url=terminalURL(raw)
    if(url && url.length<=8192){
      link=Symbol()
      this.linkTargets.set(link,url)
      this.linkSize+=url.length
      // Links are untrusted. Limit retained destination text independently
      // of the scrollback cell budget, including single-character labels.
      while(this.linkTargets.size>512 || this.linkSize>131072){
        const first=this.linkTargets.keys().next().value
        this.linkSize-=this.linkTargets.get(first).length
        this.linkTargets.delete(first)
      }
    }
    this.pen={...this.pen,link}
  }

  consume(c) {
    const p = this.page
    if (p.clipped) p.clipped = null
    if (this.state === 'string' || this.state === 'stringEsc') {
      if (c === '\x07' || c === '\x9c' || (this.state === 'stringEsc' && c === '\\')) {
        this.state=''
        this.finishLink()
      } else {
        if (this.osc!==null){
          if(this.state==='stringEsc' || this.osc.length>=8448){
            if(this.osc.startsWith('8;'))this.pen={...this.pen,link:blockedLink}
            this.osc=null
          }else if(c!==ESC){
            this.osc+=c
            if(this.osc.length<=2 && !'8;'.startsWith(this.osc))this.osc=null
          }
        }
        this.state = c === ESC ? 'stringEsc' : 'string'
      }
      return
    }
    if (c === ESC) { this.state = 'esc'; return }
    if (c === '\x18' || c === '\x1a') { this.state = ''; return }
    if (c === '\x9b') { this.state = 'csi'; this.params = ''; return }
    if (c < ' ' || (c >= '\x7f' && c <= '\x9f')) {
      if (c === '\r') this.move(0,p.y)
      else if ('\n\v\f'.includes(c)) this.index()
      else if (c === '\b') this.move(p.x-1,p.y)
      else if (c === '\t') this.move(p.x+8-p.x%8,p.y)
      else if ('\x90\x98\x9d\x9e\x9f'.includes(c)) {this.state='string';this.osc=c==='\x9d'?'':null}
      return
    }
    if (this.state === 'esc') {
      this.state = ''
      if (c === '[') { this.state = 'csi'; this.params = '' }
      else if (']P^_X'.includes(c)) {this.state='string';this.osc=c===']'?'':null}
      else if ('()*+#%'.includes(c)) this.state = 'charset'
      else if (c === '7') p.saved = [p.x,p.y]
      else if (c === '8') this.move(...p.saved)
      else if (c === 'D') this.index()
      else if (c === 'M') this.index(true)
      else if (c === 'E') { this.move(0,p.y); this.index() }
      else if (c === 'c') this.reset()
    } else if (this.state === 'charset') this.state = ''
    else if (this.state) {
      if (c >= '@' && c <= '~') {
        if (this.state === 'csi') this.csi(c)
        this.state = ''
      } else if (this.params.length < 128) this.params += c
      else this.state = 'skip'
    } else this.print(c)
  }

  write(data) {
    const chunk = typeof data === 'string' ? this.decoder.decode() + data : this.decoder.decode(data,{stream:true})
    for (const c of chunk) this.consume(c)
    if (chunk) {
      if (this.searchQuery) this.refreshSearch()
      this.changed()
    }
  }

  send(data) {
    if (this.offset) {
      this.offset = this.pixels = 0
      this.changed()
    }
    this.onData(data)
    return true
  }

  key(key, {ctrlKey:ctrl,altKey:alt,shiftKey:shift,metaKey:meta} = {}) {
    if (meta) return false
    const mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
    if (cursorKeys.has(key) || /^F[1-4]$/.test(key)) {
      const code = cursorKeys.get(key) || 'PQRS'[Number(key[1])-1]
      return this.send((mod > 1 ? CSI+'1;'+mod : this.application || !cursorKeys.has(key) ? ESC+'O' : CSI) + code)
    }
    if (tildeKeys.has(key)) return this.send(CSI + tildeKeys.get(key) + (mod > 1 ? ';'+mod : '') + '~')
    if (key === 'Tab' && shift) return this.send(CSI+'Z')
    let data = controlKeys.get(key)
    if (!data) {
      if (!key || [...key].length !== 1) return false
      data = key
      if (ctrl) {
        // Expanding Unicode case mappings such as ß → SS must not
        // accidentally type a control key into the running program.
        if (key.charCodeAt(0) > 127) return false
        const code = key.toUpperCase().charCodeAt(0)
        if (code >= 64 && code <= 95) data = String.fromCharCode(code-64)
        else if (key === ' ' || key === '2') data = '\0'
        else if (key === '?') data = '\x7f'
        else return false
      }
    }
    return this.send((alt ? ESC : '') + data)
  }

  paste(text) {
    const data = text.replace(/\r\n?/g,'\n').replace(/[\x00\x1b\x9b]/g,'')
    return this.send(this.bracketed ? CSI+'200~'+data+CSI+'201~' : data.replace(/\n/g,'\r'))
  }
}

// The projected textarea includes a newline between visual rows. Track
// the original line identity so repeating log entries never inherit another
// entry's selection, even when the bytes on screen did not change.
function selectionAfterPaint(ui,node,previous,rows,text) {
  const info=ui.fieldInfo(node)
  if(!info)return
  const [ptr,n,anchor,caret]=new Uint32Array(ui.memory.buffer,info,5)
  if(anchor===caret)return
  const start=Math.min(anchor,caret),end=Math.max(anchor,caret)
  const before=new Uint8Array(ui.memory.buffer,ptr,n)
  const after=new TextEncoder().encode(text)
  function move(at,last) {
    let row=0,base=0
    for(let i=0;i<at;i++)if(before[i]===10){row++;base=i+1}
    const line=previous[row]
    if(!line)return -1
    const col=at-base
    let offset=0
    for(const next of rows){
      const nl=after.indexOf(10,offset)
      const len=(nl===-1?after.length:nl)-offset
      if(next===line)return col<=len?offset+col:-1
      if(line.logicalId && next.logicalId===line.logicalId){
        const delta=line.logicalByte+col-next.logicalByte
        if(delta>=0 && (delta<len || (delta===len && (last || !next.wrapTo))))return offset+delta
      }
      offset+=len+1
    }
    return -1
  }
  function selected(bytes,a,b,lines){
    let offset=0,value=''
    const decoder=new TextDecoder()
    for(let i=0;i<lines.length;i++){
      const nl=bytes.indexOf(10,offset)
      const stop=nl===-1?bytes.length:nl
      if(stop>=a)value+=decoder.decode(bytes.subarray(Math.max(a,offset),Math.min(b,stop)))
      if(stop>=b)break
      if(stop>=a && !(lines[i].wrapTo && lines[i].wrapTo===lines[i+1]?.wrapFrom))value+='\n'
      offset=stop+1
    }
    return value
  }
  const left=move(start,false),right=move(end,true)
  if(left<0 || right<=left || selected(before,start,end,previous)!==selected(after,left,right,rows))return [0,0]
  return anchor<caret?[left,right]:[right,left]
}

// Render terminal output as data, even if it contains template delimiters.
export function terminalView(id, options = {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid terminal ID')
  const terminal = new Terminal(options)
  let lastHost, lastRevision, lastFocus, lastNode, lastRows
  return {
    terminal,
    html:'<textarea readonly wrap="off" data-gpu-terminal="true" data-key-only data-follow-tail tabindex="0" aria-label="Terminal" class="terminal-screen" id="'+id+'"></textarea>',
    css:'.terminal-screen{padding:0;margin:0;width:100%;border:0;background:transparent;white-space:pre;overflow:hidden;font-family:Code,monospace;font-size:13px;line-height:18px;}',
    values:{},
    render(host,focused) {
      const ui=host.ui
      const node=ui?.fieldInfo && ui?.setSelectionRange && host.node?.('#'+id)
      const retained=lastHost===host && lastNode===node
      if(retained && lastRevision===terminal.revision && lastFocus===focused)return
      const {text,runs}=terminal.viewport(focused)
      const rows=node && terminal.visibleRows().slice()
      const selection=node && retained && selectionAfterPaint(ui,node,lastRows,rows,text)
      host.viewport('#'+id,text,runs)
      if(selection)ui.setSelectionRange(node,...selection)
      lastNode=node
      lastRows=rows
      lastHost=host
      lastRevision=terminal.revision
      lastFocus=focused
    }
  }
}
