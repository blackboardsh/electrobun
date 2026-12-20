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

// One fixed set of reactive slots per viewport. Pass row labels as values,
// never as template source. The host owns node loading and file permissions.
export function fileTreeView(id, options = {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid tree ID')
  const actions = {}, values = {}
  let html = '<div id="'+id+'" class="file-tree" aria-label="Files">'
  const slots = options.slots ?? 64
  const tree = new FileTree(options)
  const auxiliary = typeof options.onAction === 'function'
  const visible = []
  for (let i=0; i<slots; i++) {
    const k = id+i
    const context = typeof options.onContext === 'function' ? ' oncontextmenu={'+k+'Context}' : ''
    if (context) actions[k+'Context'] = () => {
      const current = tree.rows[tree.offset+i]
      if (current && current === visible[i]) options.onContext(current)
    }
    if (auxiliary) html += '<div class="file-line"'+context+' class:unused={'+k+'Hide}>'
    html += '<button class="file-row"'+(auxiliary ? '' : context)+' class:chosen={'+k+'On} class:folder={'+k+'Folder} class:unused={'+k+'Hide} onclick={'+k+'Open}>{'+k+'}</button>'
    if (auxiliary) {
      html += '<button class="file-action" class:unused={'+k+'NoAction} onclick={'+k+'Action}>{'+k+'Text}</button></div>'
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
    tree, actions, values, html:html+'</div>',
    css:'.file-tree{overflow:hidden}.file-row{display:block;width:100%;height:'+tree.rowHeight+'px;text-align:left;overflow:hidden;white-space:pre;text-overflow:ellipsis}.file-row.unused{display:none}'+
      (auxiliary?'.file-line{display:flex;align-items:center}.file-line .file-row{flex:1;min-width:0;width:auto}.file-action{flex:none;height:'+tree.rowHeight+'px}.file-line.unused,.file-action.unused{display:none}':''),

    render(host,height) {
      const count = Math.min(slots,Math.max(1,Math.floor(height/tree.rowHeight)))
      const rows = tree.render(count)
      for (let i=0; i<slots; i++) {
        const row = rows[i], k = id+i
        visible[i] = row ? tree.rows[tree.offset+i] : undefined
        if (auxiliary) {
          host.set(k+'NoAction', +!row?.actionLabel)
          host.set(k+'Text', row?.actionLabel || '')
        }
        host.set(k+'Hide', +!row)
        if (!row) continue
        host.set(k+'On', +row.selected)
        host.set(k+'Folder', +row.directory)
        host.set(k,'    '.repeat(Math.min(40,row.depth))+(row.directory ? row.expanded?'-  ':'+  ':'    ')+row.label)
      }
    }
  }
}
