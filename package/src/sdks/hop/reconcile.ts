import { Event, Request, State, View } from "./ui"

// One document per guest instance. DSP1 is a packed little-endian stream.
// Header: magic, total byte count (including header), operation count.
// All numbers are u32. Strings are byte count followed by UTF-8, without
// terminator or alignment padding. Every op starts with opcode, node ID.
//   1 create element(tag)        2 create text(text)
//   3 insert/move(parent,before) 4 destroy subtree (including listeners)
//   5 set text(text)             6 set attribute(name,value)
//   7 remove attribute(name)     8 listen(event type,binding ID)
//   9 unlisten(event type,binding ID)
// Parent 0 is the mount point. Before 0 appends. The host must copy/apply
// the entire packet before reentering the guest. Never interpret text as HTML.
const MAX_BYTES: i32 = 16 * 1024 * 1024
const MAX_OPS: i32 = 262144
const MAX_DEPTH: i32 = 512
let bytes = new Uint8Array(4096)
let used: i32 = 0
let ops: i32 = 0

export function packetPointer(): usize { return bytes.dataStart }
// -1 rejects an oversized update. The preceding tree and bindings stay live.
export function packetLength(): i32 { return used }

function reserve(count: i32): bool {
  if (used < 0) return false
  if (count < 0 || count > MAX_BYTES - used) {
    used = -1
    return false
  }
  if (used + count > bytes.length) {
    let capacity = bytes.length
    while (capacity < used + count) capacity *= 2
    const grown = new Uint8Array(capacity)
    memory.copy(grown.dataStart, bytes.dataStart, usize(used))
    bytes = grown
  }
  return true
}

function word(value: i32): void {
  if (!reserve(4)) return
  store<i32>(bytes.dataStart + usize(used), value)
  used += 4
}

function stringField(value: string): void {
  if (!reserve(4)) return
  // UTF-8 takes at most three bytes per UTF-16 code unit. Only count
  // ahead when the buffer might need to grow, using the exact size so
  // an ASCII payload near MAX_BYTES still fits.
  const room = bytes.length - used - 4
  if (value.length > room / 3) {
    if (value.length > MAX_BYTES - used - 4) { used = -1; return }
    if (!reserve(4 + String.UTF8.byteLength(value))) return
  }
  const dest = bytes.dataStart + usize(used)
  const size = String.UTF8.encodeUnsafe(changetype<usize>(value), value.length,
    dest + 4, false, String.UTF8.ErrorMode.REPLACE)
  store<i32>(dest, i32(size))
  used += 4 + i32(size)
}

function op(code: i32, node: i32): void {
  if (++ops > MAX_OPS || node <= 0) {
    used = -1
    return
  }
  word(code)
  word(node)
}

class Retained {
  frozen: View | null = null
  replayIndex: ReplayIndex | null = null
  depth: i32 = 0
  text: string = ""
  attrs: Map<string,string> | null = null
  names: Array<string> | null = null
  listeners: Array<i32> | null = null
  children: Array<Retained> | null = null
  constructor(public id: i32, public key: string, public tag: string = "", public identity: string = "") {}
}

class Listener {
  constructor(public owner: State, public moduleName: string, public slot: string,
              public type: string, public action: string, public arg: string) {}
}

// data-retain-key opts a subtree into document-wide identity. Unlike
// ordinary sibling keys these must be unique per tag across the document.
// Reparent before retiring old branches so live input and session state
// travels with the actual control, including when a split replaces a leaf.
let retained = new Map<string, Retained>()
class Moves {
  fresh: Map<string, Retained> = new Map<string, Retained>()
  retired: Array<Retained> = new Array<Retained>()
}

let root = new Retained(0, "")
let bindings = new Map<i32,Listener>()
let nextNode: i32 = 1
let nextBinding: i32 = 1

export function lookup(id: i32): Request | null {
  if (!bindings.has(id)) return null
  const r = bindings.get(id)
  return new Request(r.owner, r.moduleName, new Event(r.action, r.arg), r.slot)
}

function language(path: string): string {
  const dot = path.lastIndexOf(".")
  if (dot < 0) return ""
  const ext=path.slice(dot + 1)
  if(ext=="C"||ext=="H")return "cpp"
  switch (ext.toLowerCase()) {
    case "go": return "go"
    case "odin": return "odin"
    case "c": case "h": return "c"
    case "cc": case "cxx": case "cpp": case "hh": case "hpp": case "hxx": case "ipp": return "cpp"
    case "m": return "objective-c"
    case "mm": return "objective-cpp"
    case "htm": case "html": case "svg": case "warren": return "html"
    case "css": return "css"
    case "py": return "python"
    case "sh": case "bash": case "zsh": return "shell"
    case "spark": return "typescript"
    case "ts": case "tsx": case "mts": case "cts": return "typescript"
    case "js": case "jsx": case "mjs": case "cjs": return "javascript"
    case "json": case "jsonc": case "json5": return "json"
    case "rs": return "rust"
    case "zig": return "zig"
    default: return ""
  }
}

// Snapshot attribute strings even if the caller reuses a mutable View.
// A changed 'value' must only update the live field if the host value differs,
// so the echo of a native edit preserves its caret, undo stack and composition.
function attributes(view: View, names: Array<string> | null): Map<string,string> | null {
  const editor = view.tag == "code-editor"
  const input = view.attributes
  if (input == null && !view.classes.length && !editor) return null
  const out = new Map<string,string>()
  if (view.classes.length) out.set("class", view.classes)
  if (editor) {
    out.set("data-code-editor", "")
    if (view.read("lineNumbers") == "on") out.set("data-line-numbers", "")
    out.set("wrap", "off")
    out.set("aria-label", "Source code")
    const syntax = view.read("language").length ? view.read("language") : language(view.read("path"))
    if (syntax.length) out.set("data-language", syntax)
    out.set("style", "font-family:Code,monospace;font-size:14px;white-space:pre;line-height:20px;overflow:auto;" + view.read("style") + (view.read("lineNumbers") == "on" ? ";padding-left:var(--editor-gutter-width,58px)" : ""))
  }
  if (input != null && names != null) {
    for (let i = 0; i < names.length; i++) {
      const name = names[i], value = input.get(name)
      if (editor && name == "style") continue
      if (editor && (name == "readOnly" || name == "readonly")) {
        if (value != "false" && value != "0") out.set("readonly", "")
      } else if (name == "class" && view.classes.length) {
        if (value.length) out.set(name, view.classes + " " + value)
      } else {
        out.set(name, value)
      }
    }
  }
  return out
}

// Compare the caller's current map against the retained snapshot. Keep
// order as well as values because removal ops follow that order.
function sameAttributes(prev: Retained, view: View, names: Array<string> | null): bool {
  const input = view.attributes, old = prev.attrs, keys = prev.names
  if (view.tag == "code-editor") return false
  if (old == null || keys == null) return input == null && !view.classes.length
  const offset = view.classes.length ? 1 : 0
  if (keys.length != offset + (names == null ? 0 : names.length)) return false
  if (offset && (keys[0] != "class" || old.get("class") != view.classes)) return false
  if (input != null && names != null) {
    for (let i = 0; i < names.length; i++) {
      const name = names[i]
      if (keys[i + offset] != name || old.get(name) != input.get(name)) return false
    }
  }
  return true
}

function patchAttributes(prev: Retained | null, node: Retained, view: View): void {
  const input = view.attributes
  const names: Array<string> | null = input == null ? null : input.keys()
  if (prev != null && sameAttributes(prev, view, names)) {
    node.attrs = prev.attrs
    node.names = prev.names
    return
  }
  const old: Map<string,string> | null = prev == null ? null : prev.attrs
  const previous: Array<string> | null = prev == null ? null : prev.names
  const attrs = attributes(view, names)
  node.attrs = attrs
  if (previous != null) {
    for (let i = 0; i < previous.length; i++) {
      const name = previous[i]
      if (attrs != null && attrs.has(name)) continue
      op(7, node.id)
      stringField(name)
    }
  }
  if (attrs == null) return
  const keys = attrs.keys()
  node.names = keys
  for (let i = 0; i < keys.length; i++) {
    const name = keys[i], value = attrs.get(name)
    if (old != null && old.has(name) && old.get(name) == value) continue
    op(6, node.id)
    stringField(name)
    stringField(value)
  }
}

// Stable listener IDs survive data-only updates. Rebinding a row to another
// action or owner retires its ID so delayed worker events cannot hit a new row.
function patchListeners(prev: Retained | null, node: Retained, view: View, live: Map<i32,Listener>): void {
  const old: Array<i32> | null = prev == null ? null : prev.listeners
  const handlers = view.handlers, owner = view.owner
  const count = handlers == null || owner == null ? 0 : handlers.length
  let keep = 0
  if (old != null) {
    while (keep < old.length && keep < count) {
      const r = bindings.get(old[keep]), b = handlers![keep]
      if (r.owner !== owner || r.moduleName != view.moduleName || r.slot != view.slotKey ||
          r.type != b.type || r.action != b.action || r.arg != b.arg) break
      live.set(old[keep], r)
      keep++
    }
    for (let i = keep; i < old.length; i++) {
      const id = old[i]
      op(9, node.id)
      stringField(bindings.get(id).type)
      word(id)
    }
  }
  if (owner == null || handlers == null || !count) return
  if (old != null && keep == count && count == old.length) {
    node.listeners = old
    return
  }
  const ids = new Array<i32>()
  for (let i = 0; i < keep; i++) ids.push(old![i])
  for (let i = keep; i < count; i++) {
    const id = nextBinding++
    if (id <= 0) { used = -1; return }
    const b = handlers[i]
    ids.push(id)
    live.set(id, new Listener(owner, view.moduleName, view.slotKey, b.type, b.action, b.arg))
    op(8, node.id)
    stringField(b.type)
    word(id)
  }
  node.listeners = ids
}


// A keyed fragment scopes its children without creating a layout box.
// Length prefixes disambiguate arbitrary paths and user-provided keys.
function part(value: string): string {
  return value.length.toString() + ":" + value
}

class Level {
  views: Array<View> = new Array<View>()
  keys: Array<string> = new Array<string>()
  occurrences: Map<string,i32> = new Map<string,i32>()

  add(view: View, scope: string, depth: i32): void {
    if (used < 0) return
    if (depth > MAX_DEPTH || this.views.length >= MAX_OPS) {
      used = -1
      return
    }
    if (view.tag == "fragment") {
      if (view.identity.length) scope += "f" + part(view.identity)
      this.content(view, scope, depth + 1)
      return
    }
    const retain = view.read("data-retain-key")
    if (retain.length) {
      this.views.push(view)
      this.keys.push("g" + part(view.tag) + part(retain))
      return
    }
    // Unkeyed children match by occurrence within the same tag. Adding an
    // optional heading, for instance, need not recreate a following input.
    const prefix = scope + "n" + part(view.tag) + part(view.identity)
    const occurrence = this.occurrences.has(prefix) ? this.occurrences.get(prefix) : 0
    this.occurrences.set(prefix, occurrence + 1)
    this.views.push(view)
    this.keys.push(prefix + occurrence.toString())
  }

  content(view: View, scope: string, depth: i32): void {
    if (view.text.length) this.add(new View("#text", "", view.text), scope, depth)
    const children = view.children
    if (children == null) return
    for (let i = 0; i < children.length && used >= 0; i++) this.add(children[i], scope, depth)
  }
}

// One cursor per active depth. The traversal reuses these for siblings,
// keeping deep component trees off the guest's limited call stack.
class Cursor {
  parent: Retained = root
  old: Array<Retained> | null = null
  views: Array<View> | null = null
  text: string = ""
  indices: Array<i32> | null = null
  index: i32 = -1
  before: i32 = 0
  first: i32 = i32.MAX_VALUE
}

function matchLevel(cursor: Cursor, old: Array<Retained> | null, parent: Retained, level: Level, moves: Moves): void {
  const positions = new Map<string,i32>()
  if (old != null) {
    for (let i = 0; i < old.length; i++) positions.set(old[i].key, i)
  }
  const count = level.views.length
  const indices = new Array<i32>()
  const children = new Array<Retained>()
  for (let i = 0; i < count; i++) {
    const key = level.keys[i]
    const index = positions.has(key) ? positions.get(key) : -1
    if (index >= 0) positions.delete(key)
    const global = key.startsWith("g")
    if (global && moves.fresh.has(key)) { used = -1; return }
    const id = index >= 0 ? old![index].id : global && retained.has(key) ? retained.get(key).id : nextNode++
    const view = level.views[i]
    const child = new Retained(id,key,view.tag,view.identity)
    if (global) moves.fresh.set(key,child)
    indices.push(index)
    children.push(child)
  }
  // Destroy only the top of each expired subtree. Its descendants' bindings
  // disappear with the old registry once this entire batch succeeds.
  if (old != null && positions.size) {
    for (let i = 0; i < old.length; i++) {
      if (positions.has(old[i].key)) moves.retired.push(old[i])
    }
  }
  cursor.index = count - 1
  if (!count) return
  parent.children = children
  cursor.parent = parent
  cursor.old = old
  cursor.views = level.views
  cursor.indices = indices
  cursor.before = 0
  cursor.first = i32.MAX_VALUE
}

// If sibling identities are unchanged, occurrence numbers must also be
// unchanged. Fragments need the full scoped-key matcher. A global key
// remains subject to document-wide duplicate detection below.
function sameChildren(old: Array<Retained>, view: View): bool {
  const children = view.children
  const offset = view.text.length ? 1 : 0
  if (old.length != offset + (children == null ? 0 : children.length)) return false
  if (offset && (old[0].tag != "#text" || old[0].identity.length || !old[0].key.startsWith("n"))) return false
  if (children != null) {
    for (let i = 0; i < children.length; ++i) {
      const child = children[i], prior = old[i + offset]
      if (child.tag == "fragment" || child.tag != prior.tag || child.identity != prior.identity) return false
      const retain = child.read("data-retain-key")
      if (retain.length) {
        if (prior.key != "g" + part(child.tag) + part(retain)) return false
      } else if (!prior.key.startsWith("n")) return false
    }
  }
  return true
}

// Lazily index only branches actually reused. The index belongs to a
// mounted snapshot, not a View (which can also be mounted elsewhere).
// Descendant IDs stay stable exactly as long as that snapshot is reused.
class ReplayIndex {
  ids: i32[] = []
  globals: Retained[] = []
  constructor(node: Retained, stack: Array<Retained>) {
    stack.push(node)
    while (stack.length) {
      const item = stack.pop(), ids = item.listeners
      if (ids != null) for (let i=0; i<ids.length; i++) this.ids.push(ids[i])
      const kids = item.children
      if (kids == null) continue
      for (let i=0; i<kids.length; i++) {
        const child = kids[i]
        if (child.key.startsWith("g")) this.globals.push(child)
        if (child.listeners != null || child.children != null) stack.push(child)
      }
    }
  }
  replay(live: Map<i32,Listener>, moves: Moves): void {
    for (let i=0; i<this.globals.length; i++) {
      const child = this.globals[i]
      if (moves.fresh.has(child.key)) { used = -1; return }
      moves.fresh.set(child.key,child)
    }
    for (let i=0; i<this.ids.length; i++) {
      const id = this.ids[i]
      live.set(id,bindings.get(id))
    }
  }
}

function patchTree(fresh: Retained, level: Level, live: Map<i32,Listener>, moves: Moves): void {
  const stack = new Array<Cursor>()
  const frozen = new Array<Retained>()
  stack.push(new Cursor())
  matchLevel(stack[0], root.children, fresh, level, moves)
  let depth = 0
  while (depth >= 0 && used >= 0) {
    const cursor = stack[depth]
    const i = cursor.index--
    if (i < 0) { depth--; continue }
    const children = cursor.parent.children!
    const indices = cursor.indices
    let prior: Retained | null = null
    let view: View
    let node: Retained
    if (indices == null) {
      // Stable siblings need neither a positions map nor synthesized keys.
      const prev = cursor.old![i]
      const offset = cursor.text.length ? 1 : 0
      if (offset && i == 0) {
        if (prev.text == cursor.text) children[i] = prev
        else {
          const text = new Retained(prev.id, prev.key, "#text")
          text.text = cursor.text
          children[i] = text
          op(5, text.id)
          stringField(text.text)
        }
        continue
      }
      prior = prev
      view = cursor.views![i - offset]
      node = new Retained(prev.id, prev.key, prev.tag, prev.identity)
      if (prev.key.startsWith("g")) {
        if (moves.fresh.has(prev.key)) { used = -1; return }
        moves.fresh.set(prev.key,node)
      }
      children[i] = node
    } else {
      // Walking backwards guarantees that 'before' already exists. A survivor
      // earlier than every old index to its right is already in relative order.
      const index = indices[i]
      node = children[i]
      view = cursor.views![i]
      if (index >= 0) prior = cursor.old![index]
      else if (retained.has(node.key)) prior = retained.get(node.key)
      if (prior == null) {
        const text = view.tag == "#text"
        op(text ? 2 : 1, node.id)
        stringField(text ? view.text : view.tag == "code-editor" ? "textarea" : view.tag)
      }
      if (index < 0 || index > cursor.first) {
        op(3, node.id)
        word(cursor.parent.id)
        word(cursor.before)
      } else cursor.first = index
      cursor.before = node.id
    }
    if (view.tag == "#text") {
      node.text = view.text
      if (prior != null && prior.text != node.text) {
        op(5, node.id)
        stringField(node.text)
      }
      continue
    }
    if (view.immutable) {
      node.frozen = view
      node.depth = depth
      if (prior != null && prior.frozen === view && prior.depth == depth) {
        node.attrs = prior.attrs
        node.names = prior.names
        node.listeners = prior.listeners
        node.children = prior.children
        const index = prior.replayIndex || new ReplayIndex(prior,frozen)
        node.replayIndex = index
        index.replay(live,moves)
        continue
      }
    }
    patchAttributes(prior, node, view)
    patchListeners(prior, node, view, live)
    const old: Array<Retained> | null = prior == null ? null : prior.children
    if (view.children == null && !view.text.length && old == null) continue
    if (++depth == stack.length) stack.push(new Cursor())
    const next = stack[depth]
    // A retained subtree can move deeper than its original parent. Let the
    // normal depth check reject children beyond the limit on either path.
    if (old != null && depth <= MAX_DEPTH && sameChildren(old, view)) {
      node.children = new Array<Retained>(old.length)
      next.parent = node
      next.old = old
      next.views = view.children
      next.text = view.text
      next.indices = null
      next.index = old.length - 1
    } else {
      const nested = new Level()
      nested.content(view, "", depth)
      if (used >= 0) matchLevel(next, old, node, nested, moves)
    }
  }
}

// Reuse a verified unchanged tree. Emit a fresh empty packet without
// replacing retained IDs, listener bindings or movable subtree keys.
export function reconcileUnchanged(): void {
  used = 0
  ops = 0
  word(0x31505344)
  word(12)
  word(0)
}

export function reconcile(view: View): void {
  used = 0
  ops = 0
  word(0x31505344)
  word(0)
  word(0)
  const nodeStart = nextNode, bindingStart = nextBinding
  const fresh = new Retained(0, "")
  const live = new Map<i32,Listener>()
  const level = new Level()
  level.add(view, "", 0)
  const moves = new Moves()
  if (used >= 0) patchTree(fresh, level, live, moves)
  for (let i = 0; i < moves.retired.length && used >= 0; i++) {
    const node = moves.retired[i]
    if (!moves.fresh.has(node.key)) op(4,node.id)
  }
  if (used < 0) {
    nextNode = nodeStart
    nextBinding = bindingStart
    return
  }
  store<i32>(bytes.dataStart + 4, used)
  store<i32>(bytes.dataStart + 8, ops)
  root = fresh
  retained = moves.fresh
  bindings = live
}
