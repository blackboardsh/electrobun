// Read while dispatching either a template action or a retained patch.
// Copy the borrowed bytes before calling user code or queueing a microtask.
export function treeEvent(ui) {
  const extra = ui.patchTreeEvent?.()
  if (!extra) return null
  const pointer = ui.patchEvent()
  if (!pointer) return null
  const buffer = ui.memory.buffer
  const [p,n,,,mods,x,y,button,target,currentTarget,t,l] = new Int32Array(buffer,pointer,12)
  const [source,length,detail,external] = new Uint32Array(buffer,extra,4)
  const decoder = new TextDecoder()
  const read = (offset,size) => decoder.decode(new Uint8Array(buffer,offset,size))
  return {type:read(t,l), value:read(p,n), dragKey:read(source,length),
    detail, externalDrop:!!external, mods, x, y, button, target, currentTarget}
}

// Coordinates are logical pixels. Hosts reuse a fixed number of template slots
// and supply the visible (expanded) preorder snapshot when the model changes.
export class VirtualList {
  constructor({ rowHeight = 24, onChange } = {}) {
    if (!Number.isFinite(rowHeight) || rowHeight <= 0) throw new RangeError('Expected a positive rowHeight')
    this.rowHeight = rowHeight
    this.onChange = onChange
    this.rows = []
    this.offset = 0
    this.count = 0
    this.remainder = 0
  }

  get maxOffset() {
    return Math.max(0, this.rows.length - Math.max(1, this.count))
  }

  setRows(rows) {
    this.rows = rows
    this.offset = Math.min(this.offset, this.maxOffset)
    this.remainder = 0
    this.onChange?.()
  }

  render(count = this.count) {
    if (!Number.isSafeInteger(count) || count < 0) throw new RangeError('Expected a nonnegative slot count')
    this.count = count
    this.offset = Math.min(this.offset, this.maxOffset)
    return this.rows.slice(this.offset, this.offset + count)
  }

  scroll(deltaPixels) {
    if (!Number.isFinite(deltaPixels) || !deltaPixels || !this.count) return false
    const total = deltaPixels + this.remainder
    const steps = Math.trunc(total / this.rowHeight)
    const next = Math.max(0, Math.min(this.maxOffset, this.offset + steps))
    // Do not accumulate momentum against a boundary.
    this.remainder = (next === 0 && total < 0) || (next === this.maxOffset && total > 0)
      ? 0 : total % this.rowHeight
    if (next === this.offset) return false
    this.offset = next
    this.onChange?.()
    return true
  }

  reveal(index) {
    if (!Number.isInteger(index) || index < 0 || index >= this.rows.length) return false
    this.remainder = 0
    const next = Math.max(index - Math.max(1, this.count) + 1, Math.min(index, this.offset))
    if (next === this.offset) return false
    this.offset = next
    this.onChange?.()
    return true
  }
}

export class FileTree extends VirtualList {
  constructor({ onOpen, onExpand, ...options } = {}) {
    super(options)
    this.onOpen = onOpen
    this.onExpand = onExpand
    this.selectedId = null
    this.indices = new Map()
    this.parents = []
  }

  setRows(rows) {
    const indices = new Map()
    const parents = []
    const ancestors = []
    for (let i = 0; i < rows.length; i++) {
      const { id, depth } = rows[i]
      if (typeof id !== 'string' || indices.has(id)) throw new Error('Expected unique string row IDs')
      if (!Number.isSafeInteger(depth) || depth < 0) throw new RangeError('Expected a nonnegative depth')
      while (ancestors.length && rows[ancestors.at(-1)].depth >= depth) ancestors.pop()
      parents.push(ancestors.at(-1))
      ancestors.push(i)
      indices.set(id, i)
    }
    // Inserting above the viewport keeps the same top row. Collapsing a
    // subtree moves its selected descendant to the nearest surviving parent.
    let old = this.indices.get(this.selectedId)
    while (old !== undefined && !indices.has(this.rows[old].id)) old = this.parents[old]
    this.selectedId = this.rows[old]?.id ?? null
    this.offset = indices.get(this.rows[this.offset]?.id) ?? this.offset
    this.indices = indices
    this.parents = parents
    super.setRows(rows)
  }

  select(id) {
    const index = this.indices.get(id)
    if (index === undefined) return false
    const changed = this.selectedId !== id
    this.selectedId = id
    if (!this.reveal(index) && changed) this.onChange?.()
    return true
  }

  render(count) {
    return super.render(count).map(row => ({ ...row, selected: row.id === this.selectedId }))
  }

  activate(index) {
    if (!Number.isInteger(index) || index < 0 || index >= this.count) return false
    const row = this.rows[this.offset + index]
    if (!row) return false
    this.select(row.id)
    return this._activate(row)
  }

  _activate(row) {
    if (row.directory) this.onExpand?.(row, !row.expanded)
    else this.onOpen?.(row)
    return true
  }

  key(key) {
    if (!this.rows.length) return false
    const i = this.indices.get(this.selectedId)
    const row = this.rows[i]
    const last = this.rows.length - 1
    const move = to => this.select(this.rows[Math.max(0, Math.min(last, to))].id)
    switch (key) {
      case 'Home': return move(0)
      case 'End': return move(last)
      case 'ArrowDown': return move(i === undefined ? this.offset : i + 1)
      case 'ArrowUp': return move(i === undefined ? this.offset : i - 1)
      case 'PageDown': return move((i ?? this.offset) + Math.max(1, this.count))
      case 'PageUp': return move((i ?? this.offset) - Math.max(1, this.count))
      case 'ArrowRight':
        if (!row) return move(this.offset)
        if (row.directory && !row.expanded) return this._activate(row)
        if (this.parents[i + 1] === i) return move(i + 1)
        return true
      case 'ArrowLeft':
        if (!row) return move(this.offset)
        if (row.directory && row.expanded) return this._activate(row)
        if (this.parents[i] !== undefined) return move(this.parents[i])
        return true
      case 'Enter':
      case ' ':
        return row ? this._activate(row) : false
      default: return false
    }
  }
}

// Keep a row identity across scroll and never dispatch a recycled slot's click.
function dragRows(id, tree, visible, options) {
  let host, press, highlight = -1, timer
  const live = row => row && tree.rows[tree.indices.get(row.id)] === row
  const inside = ([left,top,width,height],x,y) =>
    x>=left && x<left+width && y>=top && y<top+height

  function hit(x,y) {
    if (!host || !inside(host.bounds('#'+id),x,y)) return
    const top = host.bounds('#'+id+'Row0')[1]
    const slot = Math.floor((y-top)/tree.rowHeight)
    const row = visible[slot]
    if (row && row===tree.rows[tree.offset+slot] && inside(host.bounds('#'+id+'Row'+slot),x,y))
      return {slot,row}
  }
  function mark(slot=-1) {
    if (slot===highlight) return
    if (highlight>=0) host.set(id+highlight+'Drop',0)
    if (slot>=0) host.set(id+slot+'Drop',1)
    highlight = slot
  }
  function cancel() {
    clearTimeout(timer)
    press = undefined
    mark()
  }
  function hover() {
    clearTimeout(timer)
    const {source,x,y} = press
    const target = hit(x,y)
    const valid = live(source) && target && source!==target.row &&
      (!options.canDrop || options.canDrop(source,target.row))
    mark(valid ? target.slot : -1)
    const bounds = host.bounds('#'+id)
    const top = host.bounds('#'+id+'Row0')[1]
    const bottom = Math.min(bounds[1]+bounds[3],top+tree.count*tree.rowHeight)
    const edge = Math.min(tree.rowHeight*.65,(bottom-top)/3)
    const direction = y<top+edge ? -1 : y>=bottom-edge ? 1 : 0
    if (direction && live(source) && inside(bounds,x,y)) {
      timer = setTimeout(()=>{
        if (tree.scroll(direction*tree.rowHeight)) {
          mark()
          // The host renders the newly visible slots via onChange.
          if (press) timer = setTimeout(hover,55)
        }
      },85)
    }
    return valid ? target.row : undefined
  }
  function pointer(type,x,y,event) {
    if (type==='pointerdown') {
      cancel()
      const source = hit(x,y)?.row
      if (!source || (options.canDrag && !options.canDrag(source))) return false
      press = {source,x,y,drag:false}
      return true
    }
    if (!press) return false
    if (type==='pointercancel' || type==='pointerleave') {
      cancel()
      return true
    }
    const {source} = press
    if (!press.drag && Math.hypot(x-press.x,y-press.y)>5) press.drag=true
    if (press.drag) {
      press.x=x
      press.y=y
      const target = hover()
      if (type==='pointerup') {
        cancel()
        if (target) options.onDrop(source,target,{copy:event.ctrlKey||event.altKey})
      }
    } else if (type==='pointerup') {
      const target = hit(x,y)
      cancel()
      if (target?.row===source) tree.activate(target.slot)
    }
    return true
  }
  return {pointer, bind(surface) {host=surface}, dispose() {cancel();host=undefined}}
}

// One fixed set of reactive slots per viewport. Pass row labels as values,
// never as template source. The host owns node loading and file permissions.
export function fileTreeView(id, options = {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid tree ID')
  const actions = {}, values = {}
  let html = '<div id="'+id+'" class="file-tree" aria-label="Files">'
  const slots = options.slots ?? 64
  const tree = new FileTree(options)
  const decorated = typeof options.icon === 'function'
  const auxiliary = typeof options.onAction === 'function'
  const secondary = auxiliary && typeof options.onSecondary === "function"
  const visible = []
  const drag = options.onDrop && dragRows(id,tree,visible,options)
  for (let i=0; i<slots; i++) {
    const k = id+i
    const drop = drag ? ' id="'+id+'Row'+i+'" class:dropTarget={'+k+'Drop}' : ''
    if (drag) values[k+'Drop']=0
    const context = typeof options.onContext === 'function' ? ' oncontextmenu={'+k+'Context}' : ''
    if (context) actions[k+'Context'] = () => {
      const current = tree.rows[tree.offset+i]
      if (current && current === visible[i]) options.onContext(current)
    }
    if (auxiliary) html += '<div class="file-line"'+context+' class:unused={'+k+'Hide}>'
    let content = '{'+k+'}'
    if (decorated) {
      values[k+'Icon'] = values[k+'Indent'] = values[k+'Name'] = ''
      values[k+'Expanded'] = 0
      content = '<span class="file-indent" style={'+k+'Indent}></span>'+
        '<span class="file-arrow"><span class:unused={!'+k+'Folder}>'+
        '<span class:unused={'+k+'Expanded}><svg width="10" height="10" viewBox="0 0 10 10"><path fill="currentColor" d="M3 2l4 3-4 3Z"/></svg></span>'+
        '<span class:unused={!'+k+'Expanded}><svg width="10" height="10" viewBox="0 0 10 10"><path fill="currentColor" d="M2 3l3 4 3-4Z"/></svg></span></span></span><img class="file-icon" width="16" height="16" src={'+k+'Icon}>'+
        '<span class="file-caption">{'+k+'Name}</span>'
    }
    html += '<button class="file-row"'+(decorated?' aria-label={'+k+'}':'')+drop+(auxiliary ? '' : context)+' class:chosen={'+k+'On} class:folder={'+k+'Folder} class:unused={'+k+'Hide} onclick={'+k+'Open}>'+content+'</button>'
    if (auxiliary) {
      html += '<button class="file-action" class:unused={'+k+'NoAction} aria-label={'+k+'Text} onclick={'+k+'Action}>{'+k+'Glyph}</button>'
      values[k+'Glyph'] = ''
      if (secondary) {
        html += '<button class="file-secondary" class:unused={'+k+'NoSecondary} aria-label={'+k+'SecondaryLabel} onclick={'+k+'Secondary}><img width="14" height="14" src={'+k+'SecondaryIcon}></button>'
        values[k+'SecondaryLabel'] = values[k+'SecondaryIcon'] = ''
        values[k+'NoSecondary'] = 1
        actions[k+'Secondary'] = () => {
          const current = tree.rows[tree.offset+i]
          if (current?.secondaryLabel && current === visible[i]) options.onSecondary(current)
        }
      }
      html += '</div>'
      values[k+'NoAction'] = 1
      values[k+'Text'] = ''
      actions[k+'Action'] = () => {
        // A refresh between paint and pointer-up must never run a different row's action.
        const current = tree.rows[tree.offset+i]
        if (current?.actionLabel && current === visible[i]) options.onAction(current)
      }
    }
    actions[k+'Open'] = () => tree.activate(i)
    values[k] = ''
    values[k+'Hide'] = 1
    values[k+'On'] = values[k+'Folder'] = 0
  }
  return {
    pointer:drag?.pointer, dispose(){drag?.dispose()},
    tree, actions, values, html:html+'</div>',
    css:'.file-tree{overflow:hidden}.file-row{display:block;width:100%;height:'+tree.rowHeight+'px;text-align:left;overflow:hidden;white-space:pre;text-overflow:ellipsis}.file-row.unused{display:none}'+
      (decorated?'#'+id+' .file-row{display:flex;align-items:center;justify-content:flex-start;padding:0 5px}#'+id+' .file-row.unused{display:none}'+
        '.file-indent,.file-icon,.file-arrow{flex-shrink:0;pointer-events:none}.file-arrow{width:14px}.file-arrow .unused{display:none}.file-caption{margin-left:5px;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;pointer-events:none}':'')+
      (drag?'#'+id+' .file-row.dropTarget{background:#67452e;color:#fff0df}':'')+
      (auxiliary?'.file-line{display:flex;align-items:center}.file-line .file-row{flex:1;min-width:0;width:auto}.file-action{flex:none;height:'+tree.rowHeight+'px}.file-line.unused,.file-action.unused,.file-secondary.unused{display:none}':''),

    render(host,height) {
      drag?.bind(host)
      const count = Math.min(slots,Math.max(1,Math.floor(height/tree.rowHeight)))
      const rows = tree.render(count)
      for (let i=0; i<slots; i++) {
        const row = rows[i], k = id+i
        visible[i] = row ? tree.rows[tree.offset+i] : undefined
        if (auxiliary) {
          host.set(k+'NoAction', +!row?.actionLabel)
          host.set(k+'Text', row?.actionLabel || '')
          host.set(k+'Glyph', row?.actionGlyph || row?.actionLabel || '')
          if (secondary) {
            host.set(k+'NoSecondary', +!row?.secondaryLabel)
            host.set(k+'SecondaryLabel', row?.secondaryLabel || '')
            host.set(k+'SecondaryIcon', row?.secondaryIcon || '')
          }
        }
        host.set(k+'Hide', +!row)
        if (!row) continue
        if (decorated) {
          const depth = Math.min(40,Math.max(0,options.indentDepth?.(row) ?? row.depth))
          host.set(k+'Indent','width:'+depth*16+'px')
          host.set(k+'Expanded',+!!row.expanded)
          host.set(k+'Icon',options.icon(row) || '')
          host.set(k+'Name',row.label)
        }
        host.set(k+'On', +row.selected)
        host.set(k+'Folder', +row.directory)
        host.set(k,'    '.repeat(Math.min(40,row.depth))+(row.directory ? row.expanded?'-  ':'+  ':'    ')+row.label)
      }
    }
  }
}
