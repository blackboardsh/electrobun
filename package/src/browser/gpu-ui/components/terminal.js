// Text-only VT screen. No host permissions or renderer dependencies. Output is
// untrusted text; even OSC/DCS payloads are discarded without accumulating them.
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

export class Terminal {
  constructor({cols = 80, rows = 24, onData = () => {}, onChange = () => {},
    lineHeight = 18, scrollback = 2000} = {}) {
    this.cols = dimension(cols, 512)
    this.rows = dimension(rows, 256)
    this.lineHeight = dimension(lineHeight, 512)
    this.scrollback = clamp(Math.floor(scrollback) || 0, 0, 10000)
    this.onData = onData
    this.onChange = onChange
    this.decoder = new TextDecoder()
    this.reset()
  }

  screen() {
    return {lines:Array.from({length:this.rows}, blank), x:0, y:0, top:0,
      bottom:this.rows-1, pending:false, saved:[0,0]}
  }

  reset() {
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

  lines() {
    const first = this.history.length - this.offset
    const visible = this.normal ? this.page.lines :
      this.history.slice(first, first + this.rows).concat(this.page.lines.slice(0, Math.max(0,this.rows-this.offset)))
    return visible.map(line => Array.from(line, c => c ?? ' ').join('').replace(/ +$/, ''))
  }

  scroll(deltaPixels) {
    if (this.normal || !Number.isFinite(deltaPixels)) return
    this.pixels += deltaPixels
    const delta = Math.trunc(this.pixels / this.lineHeight)
    this.pixels %= this.lineHeight
    const next = clamp(this.offset - delta, 0, this.history.length)
    if (next !== this.offset) {
      this.offset = next
      this.onChange(this)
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
    const crop = line => {
      if (line.length > cols) {
        splitWide(line,cols)
        line.length = cols
      }
    }
    this.cols = cols
    this.rows = rows
    this.history.forEach(crop)
    this.trimHistory()
    for (const p of [this.page, this.normal]) {
      if (!p) continue
      p.lines.forEach(crop)
      const primary = p === (this.normal ?? this.page)
      while (p.y >= rows) {
        const line = p.lines.shift()
        if (primary) this.remember(line)
        p.y--
      }
      if (p.lines.length > rows) p.lines.length = rows
      while (p.lines.length < rows) {
        if (primary && this.history.length) {
          p.lines.unshift(this.history.pop())
          p.y++
        } else p.lines.push(blank())
      }
      p.x = Math.min(p.x,cols-1)
      p.top = 0
      p.bottom = rows-1
      p.pending = false
    }
    this.offset = 0
    this.onChange(this)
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
    if (/^[\p{Mark}\u200d\u{1f3fb}-\u{1f3ff}]$/u.test(c) || row[prev]?.endsWith('\u200d')) {
      if (row[prev] && row[prev].length < 24) row[prev] += c
      return
    }
    let width = this.cols > 1 && wide(c) ? 2 : 1
    if (this.wrap && (p.pending || p.x+width > this.cols)) {
      p.x = 0
      this.index()
    }
    if (p.x + width > this.cols) width = 1
    const line = p.lines[p.y]
    splitWide(line,p.x)
    if (this.insert) this.edit('@',width)
    splitWide(line,p.x+width)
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
      splitWide(row,this.cols)
      row.length = Math.min(row.length,this.cols)
    } else {
      splitWide(row,x+count)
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
        this.normal = this.page
        this.page = this.screen()
      } else if (!enabled && this.normal) {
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
    if (priv || op === 'm') return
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
        if (a === 1) { splitWide(lines[y],x+1); lines[y].fill(' ',0,x+1) }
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

  consume(c) {
    const p = this.page
    if (this.state === 'string' || this.state === 'stringEsc') {
      if (c === '\x07' || c === '\x9c' || (this.state === 'stringEsc' && c === '\\')) this.state = ''
      else this.state = c === ESC ? 'stringEsc' : 'string'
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
      else if ('\x90\x98\x9d\x9e\x9f'.includes(c)) this.state = 'string'
      return
    }
    if (this.state === 'esc') {
      this.state = ''
      if (c === '[') { this.state = 'csi'; this.params = '' }
      else if (']P^_X'.includes(c)) this.state = 'string'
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
    if (chunk) this.onChange(this)
  }

  send(data) {
    if (this.offset) {
      this.offset = this.pixels = 0
      this.onChange(this)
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

// Render terminal output as data, even if it contains template delimiters.
export function terminalView(id, options = {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid terminal ID')
  const terminal = new Terminal(options)
  return {
    terminal,
    html:'<div tabindex="0" role="group" aria-label="Terminal" class="terminal-screen" id="'+id+'">{'+id+'Lines}</div>',
    css:'.terminal-screen{white-space:pre;overflow:hidden;font-family:Code,monospace;font-size:13px;line-height:18px;}',
    values:{[id+'Lines']:''},
    render(host,focused) {
      const lines = terminal.lines()
      const {x,y,visible} = terminal.cursor
      if (visible && focused && y<lines.length && y>=0) {
        const line = lines[y].padEnd(x+1)
        lines[y] = line.slice(0,x)+'█'+line.slice(x+1)
      }
      host.set(id+'Lines',lines.join('\n'))
    }
  }
}
