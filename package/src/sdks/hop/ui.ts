// Shared Spark components. No platform types or JS objects cross the view boundary.
// State is owned by the workspace or by a stable pane/tab record, never a paint.
export class Event {
  key: string = ""
  shift: bool = false
  ctrl: bool = false
  alt: bool = false
  meta: bool = false
  button: i32 = 0
  x: i32 = 0
  y: i32 = 0
  prevented: bool = false
  stopped: bool = false
  constructor(public action: string = "", public arg: string = "", public value: string = "") {}
  preventDefault(): void { this.prevented = true }
  stopPropagation(): void { this.stopped = true }
}

export class Request {
  // A child can supply service data while the enclosing component handles
  // the reply. Match the mount itself, including after close/reopen.
  recipient: Request | null = null
  options: State | null = null
  constructor(public owner: State, public module: string, public event: Event, public slot: string = "") {}
}

export let currentMount: Request | null = null
export function enter(mount: Request | null): void { currentMount = mount }

// A synchronous observation of state read by a pure component. Keep the
// array itself as well as its contents. Callers may sort or splice the raw
// Array returned by rows() without going through a State setter.
let tracking: ReadSet | null = null
let trackId: u64 = 0
let changeId: u64 = 0
class SharedRevision { serial: u64 = 0 }

class FieldMatch {
  constructor(public state: State, public field: string, public expected: string, public result: bool) {}
}

// One leaf component can project a few fields from a frequently changing
// record. Save its inputs once, then only compare them after a revision
// change. Lists and geometry still take the regular whole-record path.
class FieldProjection {
  revision: u64
  keys: string[] = []
  values: Array<string|null> = []
  names: string[] = []
  children: State[] = []
  constructor(public source: State) { this.revision = source.revision() }
  field(fields: Map<string,string>, key: string): void {
    if (this.keys.indexOf(key) >= 0) return
    this.keys.push(key)
    this.values.push(fields.has(key) ? fields.get(key) : null)
  }
}

class ObservedSlice {
  constructor(public source: State[], public length: i32, public start: i32, public items: State[]) {}
  current(): bool {
    return this.source.length == this.length && (!this.items.length ||
      memory.compare(this.source.dataStart + usize(this.start) * sizeof<usize>(), this.items.dataStart,
        usize(this.items.length) * sizeof<usize>()) == 0)
  }
}

export class ReadSet {
  projection: FieldProjection | null = null
  // Like begin(), but unrelated fields on this record need not wake
  // this observer. Workspace roots already track individual fields.
  beginFields(record: State): void {
    this.begin()
    if (record !== record.root()) this.projection = new FieldProjection(record)
  }
  private slices: ObservedSlice[] | null = null
  range(items: State[], start: i32, end: i32): void {
    if (this.slices == null) this.slices = []
    this.slices!.push(new ObservedSlice(items, items.length, start, items.slice(start,end)))
  }
  id: u64 = ++trackId
  private states: State[] = []
  private revisions: u64[] = []
  private arrays: Array<Array<State>> = []
  private copies: Array<Array<State>> = []
  private seen: Set<Array<State>> = new Set<Array<State>>()
  // A workspace root has many unrelated fields. Avoid invalidating every
  // slate when a single field (for example, the current tab) changes.
  private fieldOwner: Map<string,string> | null = null
  private keys: string[] = []
  private values: Array<string|null> = []
  private observed: Set<string> = new Set<string>()
  field(fields: Map<string,string>, key: string): void {
    if (this.fieldOwner == null) this.fieldOwner = fields
    else if (this.fieldOwner !== fields) { this.eligible = false; return }
    if (this.observed.has(key)) return
    this.observed.add(key)
    this.keys.push(key)
    this.values.push(fields.has(key) ? fields.get(key) : null)
  }
  private checks: FieldMatch[] | null = null
  match(state: State, field: string, expected: string, result: bool): void {
    if (this.checks == null) this.checks = []
    const checks = this.checks!
    // A list often repeats the same guard once per visible row.
    if (checks.length) {
      const last = checks[checks.length-1]
      if (last.state === state && last.field == field && last.expected == expected) {
        if (last.result != result) this.eligible = false
        return
      }
    }
    checks.push(new FieldMatch(state, field, expected, result))
  }
  private eligible: bool = true
  private complete: bool = false
  // While recording a parent view, both rendering a new child and
  // reusing a cached child must contribute the child's dependencies.
  private outer: ReadSet | null = null
  private nested: ReadSet[] | null = null
  private started: bool = false
  private depend(child: ReadSet): void {
    if (this.nested == null) this.nested = []
    this.nested!.push(child)
  }
  // Observations are synchronous and single-use. Never reuse a partial read.
  begin(): void {
    assert(!this.started)
    this.started = true
    this.outer = tracking
    tracking = this
  }
  end(): void {
    assert(tracking === this)
    const outer = this.outer
    tracking = outer
    this.outer = null
    if (outer != null) outer.depend(this)
    const projection = this.projection
    if (projection != null && projection.revision != projection.source.revision()) this.eligible = false
    this.complete = true
    this.observed.clear()
    this.seen.clear()
  }
  invalidate(): void { this.eligible = false }
  observe(s: State): void {
    this.states.push(s)
    this.revisions.push(s.revision())
  }
  list(items: State[]): void {
    if (this.seen.has(items)) return
    if (items.length > 16384) { this.eligible = false; return }
    this.seen.add(items)
    this.arrays.push(items)
    this.copies.push(items.slice())
  }
  // Test an existing snapshot for reuse as part of a new observation.
  // A miss must not introduce stale dependencies into the replacement.
  reuse(): bool {
    const owner = tracking
    tracking = null
    const valid = this.current()
    tracking = owner
    if (valid && owner != null) owner.depend(this)
    return valid
  }
  current(): bool {
    if (!this.eligible || !this.complete) return false
    for (let i=0; i<this.states.length; i++)
      if (this.states[i].revision() != this.revisions[i]) return false
    const projection = this.projection
    if (projection != null && projection.revision != projection.source.revision() &&
        !projection.source.checkProjection(projection)) return false
    const checks = this.checks
    if (checks != null) for (let i=0; i<checks.length; i++) {
      const test = checks[i]
      if (test.state.matches(test.field, test.expected) != test.result) return false
    }
    const fields = this.fieldOwner
    if (fields != null) for (let i=0; i<this.keys.length; i++) {
      const name = this.keys[i], value = this.values[i]
      if (value == null ? fields.has(name) : !fields.has(name) || fields.get(name) != value) return false
    }
    for (let i=0; i<this.arrays.length; i++) {
      const live = this.arrays[i], copy = this.copies[i]
      if (live.length != copy.length) return false
      // State arrays contain object references. Compare the exact pointer
      // sequence, including ordering and duplicates, in one contiguous pass.
      if (live.length && memory.compare(live.dataStart,copy.dataStart,usize(live.length)*sizeof<usize>()) != 0) return false
    }
    const slices = this.slices
    if (slices != null) for (let i=0; i<slices.length; i++) if (!slices[i].current()) return false
    const children = this.nested
    if (children != null) for (let i=0; i<children.length; i++) {
      if (!children[i].current()) return false
    }
    return true
  }
}

export type RowRenderer = (owner: State, item: State, index: i32) => View

// Capture the first visible row, including pixels clipped above the viewport.
// A caller can supply the row's new index when restoring after a reorder.
export class ListAnchor {
  constructor(public index: i32, public inset: i32) {}
}

class SavedRow {
  mount: Request | null = currentMount
  module: string
  slot: string
  constructor(public owner: State, public item: State, public render: RowRenderer,
              public reads: ReadSet, public view: View) {
    this.module = owner.component
    this.slot = owner.slotKey
  }
}

// Reusable list geometry for arbitrary row views. Indices are zero-based
// and end is exclusive. Fixed-height lists need no measurement storage.
export class VirtualList {
  start: i32 = 0
  end: i32 = 0
  before: i32 = 0
  after: i32 = 0
  top: i32 = 0
  private height: i32 = 1
  private buffer: i32 = 0
  private estimate: i32 = 0
  private count: i32 = 0
  private startSent: bool = false
  private endSent: bool = false
  // A prefix can be taller than the largest public scroll coordinate.
  // Keep it exact through the binary search and all measurement corrections.
  // Reserve half the unsigned index space on each side. A prepended page
  // just moves the origin, leaving all measured rows at their old keys.
  private origin: u32 = 0x80000000
  private deltas: Map<u32,i64> | null = null
  private offset(index: i32): i64 {
    let value = i64(index) * this.estimate
    const tree = this.deltas
    if (tree != null) for (let i=this.origin+u32(index); i>this.origin; i&=i-1) {
      if (tree.has(i)) value += tree.get(i)
    }
    return value
  }
  private indexAt(pixel: i64): i32 {
    if (this.deltas == null) return i32(min<i64>(this.count, pixel / this.estimate))
    let lo = 0, hi = this.count
    while (lo < hi) {
      const mid = lo + ((hi-lo) >> 1)
      if (this.offset(mid+1) <= pixel) lo = mid+1
      else hi = mid
    }
    return lo
  }
  // Sparse prefix sums allow appending pages without rebuilding row offsets.
  measure(index: i32, height: i32): bool {
    if (index < 0 || index >= this.count || height < 1) return false
    const delta = i64(height) - (this.offset(index+1)-this.offset(index))
    if (!delta) return false
    if (this.deltas == null) this.deltas = new Map<u32,i64>()
    const tree = this.deltas!
    for (let i=this.origin+u32(index)+1; i!=0; i+=i & (0-i))
      tree.set(i, (tree.has(i) ? tree.get(i) : 0) + delta)
    return true
  }
  private clampTop(value: i64): i32 {
    return i32(max<i64>(0,min<i64>(i32.MAX_VALUE,min<i64>(value,this.offset(this.count)-this.height))))
  }
  // Return a scroll target for the viewport's .scrollTop(). Unmeasured
  // rows use the estimate. Position 0, .5 and 1 align start, center and end.
  scrollToIndex(index: i32, position: f64 = 0, inset: i32 = 0): i32 {
    if (index < 0 || index >= this.count) return this.top
    const row = this.offset(index)
    const free = this.height - (this.offset(index+1) - row)
    const alignment = isFinite(position) ? max<f64>(0,min<f64>(1,position)) : 0
    return this.clampTop(row - i64(Math.round(f64(free)*alignment)) - inset)
  }
  scrollToEnd(): i32 { return this.clampTop(this.offset(this.count)) }
  anchor(): ListAnchor {
    if (!this.count) return new ListAnchor(-1,0)
    const index = min(this.count-1,this.indexAt(this.top))
    return new ListAnchor(index, i32(this.offset(index)-this.top))
  }
  restoreAnchor(anchor: ListAnchor, index: i32 = -1): i32 {
    if (anchor.index < 0) return this.top
    return this.scrollToIndex(index < 0 ? anchor.index : index,0,anchor.inset)
  }
  // Call once before updating the range with the new length. Preserve
  // measured heights, even when pages are prepended and appended together.
  prepend(count: i32): i32 {
    if (count <= 0 || count > i32.MAX_VALUE-this.count) return this.top
    this.origin -= u32(count)
    const target = this.count ? i64(this.top) + i64(count)*this.estimate : 0
    this.count += count
    this.startSent = false
    this.saved = null
    this.update(this.count,this.clampTop(target),this.height,this.estimate,this.buffer)
    return this.top
  }
  // Call from layout handlers. Trigger once on entry and rearm after
  // leaving the threshold or adding a page at the corresponding edge.
  startReached(distance: i32 = 0): bool {
    const near = this.count > 0 && this.top <= max(0,distance)
    const reached = near && !this.startSent
    this.startSent = near
    return reached
  }
  endReached(distance: i32 = 0): bool {
    const near = this.count > 0 && this.offset(this.count)-this.height-this.top <= max(0,distance)
    const reached = near && !this.endSent
    this.endSent = near
    return reached
  }
  // Opt in only for pure rows that read tracked state and return a fresh,
  // complete subtree. Unlike render(), these views must not be mutated.
  private saved: Map<i32,SavedRow> | null = null
  cachedRow(owner: State, item: State, index: i32, renderItem: RowRenderer): View {
    assert(index >= this.start && index < this.end)
    if (this.saved == null) this.saved = new Map<i32,SavedRow>()
    const saved = this.saved!
    if (saved.has(index)) {
      const prior = saved.get(index)
      if (prior.item === item && prior.owner === owner && prior.mount === currentMount &&
          prior.module == owner.component && prior.slot == owner.slotKey &&
          prior.render === renderItem && prior.reads.reuse()) return prior.view
    }
    const reads = new ReadSet()
    reads.begin()
    const row = this.row(owner,item,index,renderItem)
    reads.end()
    if (reads.current()) saved.set(index,new SavedRow(owner,item,renderItem,reads,row.assumeImmutable()))
    else saved.delete(index)
    return row
  }
  private row(owner: State, item: State, index: i32, renderItem: RowRenderer | null): View {
    const row = renderItem != null ? renderItem(owner,item,index)
      : h("div","eb-virtual-row",item.get("label",item.get("name")))
        .attr("role","listitem").style("height:"+this.estimate.toString()+"px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis")
    if (!row.identity.length) row.key(item.get("id",index.toString()))
    return row.attr("aria-posinset",(index+1).toString()).attr("aria-setsize",this.count.toString())
  }
  render(owner: State, key: string, renderItem: RowRenderer | null = null, cache: bool = false): View {
    const group = h("div","eb-virtual-rows").attr("role","list")
    const items = owner.visibleRows(key,this)
    if (!cache || renderItem == null) this.saved = null
    if (this.before) group.add(this.spacer("before",this.before))
    for (let i=0; i<items.length; i++) {
      const index = this.start+i, item = items[i]
      group.add(cache && renderItem != null ? this.cachedRow(owner,item,index,renderItem)
        : this.row(owner,item,index,renderItem))
    }
    if (this.after) group.add(this.spacer("after",this.after))
    return group
  }
  private spacer(key: string, height: i32): View {
    return h("div").key("space:"+key).attr("aria-hidden","true").style("height:"+height.toString()+"px;flex:none")
  }
  reset(): void {
    this.deltas = null
    this.origin = 0x80000000
    this.saved = null
    this.startSent = this.endSent = false
  }
  update(count: i32, top: i32, height: i32, estimate: i32, overscan: i32): void {
    estimate = max(1,estimate)
    if (this.estimate != estimate || count < this.count) this.reset()
    this.estimate = estimate
    if (count != this.count) {
      this.saved = null // aria-setsize changed
      this.endSent = false
    }
    const oldStart = this.start, oldEnd = this.end
    this.count = max(0,count)
    const total = this.offset(this.count)
    height = max(1,height)
    top = i32(max<i64>(0,min<i64>(top,total-height)))
    overscan = max(0,overscan)
    this.top = top
    this.height = height
    this.buffer = overscan
    this.start = this.indexAt(max(0,top-overscan))
    // Overscan can run past the signed pixel limit even if every offset fits.
    const last = min<i64>(total, i64(top)+height+overscan)-1
    this.end = last < 0 ? 0 : this.indexAt(last)+1
    this.before = i32(this.offset(this.start)) // always <= top
    this.after = i32(min<i64>(i32.MAX_VALUE, total-this.offset(this.end)))
    // Retain only the overlap. Never keep a per-record cache for the full list.
    const saved = this.saved
    if (saved != null && (this.start != oldStart || this.end != oldEnd)) {
      if (this.start >= oldEnd || this.end <= oldStart) this.saved = null
      else {
        const keys = saved.keys()
        for (let i=0; i<keys.length; ++i) {
          const index = keys[i]
          if (index < this.start || index >= this.end) saved.delete(index)
        }
      }
    }
  }
}

export class State {
  private geometry: VirtualList | null = null
  // Use a dedicated viewport state per list.
  virtualList(count:i32, top:i32, height:i32, estimate:i32, overscan:i32 = 240): VirtualList {
    this.read()
    if (this.geometry == null) this.geometry = new VirtualList()
    this.geometry!.update(count,top,height,estimate,overscan)
    return this.geometry!
  }
  measureRow(index:i32, height:i32): void {
    if (this.geometry != null && this.geometry!.measure(index,height)) this.changed()
  }
  resetRows(): void {
    if (this.geometry != null) { this.geometry = null; this.changed() }
  }
  rowCount(key: string): i32 {
    this.read()
    const lists = this.lists
    if (lists == null || !lists.has(key)) return 0
    const items = lists.get(key)
    if (tracking != null) tracking!.range(items,0,0)
    return items.length
  }
  visibleRows(key: string, range: VirtualList): State[] {
    this.read()
    const lists = this.lists
    if (lists == null || !lists.has(key)) return []
    const items = lists.get(key)
    const start = min(range.start,items.length), end = min(range.end,items.length)
    if (tracking != null) tracking!.range(items,start,end)
    return items.slice(start,end)
  }
  private stamp: u64 = 0
  private serial: u64 = 0
  private shared: SharedRevision | null = null
  revision(): u64 {
    const shared = this.shared
    return shared != null && shared.serial > this.serial ? shared.serial : this.serial
  }
  @inline private read(): void {
    const observer = tracking
    if (observer != null && this.stamp != observer.id) {
      this.stamp = observer.id
      observer.observe(this)
    }
  }
  @inline private changed(): void {
    this.serial = ++changeId
    const shared = this.shared
    if (shared != null) shared.serial = this.serial
  }
  private parent: State | null
  private fields: Map<string,string> = new Map<string,string>()
  private children: Map<string,State> | null = null
  private lists: Map<string,Array<State>> | null = null
  slotKey: string = ""
  component: string = ""
  constructor(root: State | null = null) {
    this.parent = root == null ? null : root.root()
  }
  root(): State {
    const owner = this.parent
    return owner == null ? this : owner
  }
  adopt(other: State): void {
    if (this === other) return
    // adopt shares storage by design. Mutations through either alias must
    // invalidate earlier observations, even if one later adopts a third.
    if (other.shared == null) other.shared = new SharedRevision()
    this.shared = other.shared
    this.serial = ++changeId
    this.fields = other.fields
    this.children = other.children
    this.lists = other.lists
  }
  checkProjection(snapshot: FieldProjection): bool {
    for (let i=0; i<snapshot.keys.length; i++) {
      const key = snapshot.keys[i], value = snapshot.values[i]
      if (value == null ? this.fields.has(key) :
          !this.fields.has(key) || this.fields.get(key) != value) return false
    }
    const children = this.children
    for (let i=0; i<snapshot.names.length; i++) {
      const name = snapshot.names[i]
      if (children == null || !children.has(name) || children.get(name) !== snapshot.children[i]) return false
    }
    snapshot.revision = this.revision()
    return true
  }
  @inline private readField(key: string): void {
    const observer = tracking
    if (observer == null) return
    const projection = observer.projection
    if (projection != null && projection.source === this) {
      projection.field(this.fields,key)
      return
    }
    this.read()
    if (this.parent == null) observer.field(this.fields,key)
  }
  has(key: string): bool { this.readField(key); return this.fields.has(key) }
  // Like get(key) == value. A pure view that observes only this condition
  // stays current across changes that keep the result unchanged.
  matches(key: string, value: string): bool {
    const result = this.fields.has(key) ? this.fields.get(key) == value : value.length == 0
    const observer = tracking
    if (observer != null) observer.match(this,key,value,result)
    return result
  }
  get(key: string, fallback: string = ""): string {
    this.readField(key)
    return this.fields.has(key) ? this.fields.get(key) : fallback
  }
  set(key: string, value: string): void {
    // A derived value synchronized while building a view is an input too.
    // If a host overwrites it later, the view must synchronize it again.
    if (tracking != null) this.readField(key)
    if (this.fields.has(key) && this.fields.get(key) == value) return
    this.fields.set(key,value)
    if (this.parent != null || this.shared != null) this.changed()
  }
  remove(key: string): void {
    // Removing a key also removes children and lists under that name.
    if (tracking != null) { this.read(); this.readField(key) }
    let changed = this.fields.delete(key) && (this.parent != null || this.shared != null)
    const children = this.children, lists = this.lists
    if (children != null && children.delete(key)) changed = true
    if (lists != null && lists.delete(key)) changed = true
    if (changed) this.changed()
  }
  flag(key: string): bool {
    const value = this.get(key)
    return value == "true" || value == "1"
  }
  setFlag(key: string, value: bool): void { this.set(key,value ? "true" : "false") }
  num(key: string, fallback: i32 = 0): i32 {
    const value = this.get(key)
    if (!value.length) return fallback
    const n = parseFloat(value)
    return isFinite(n) ? i32(n) : fallback
  }
  setNum(key: string, value: i32): void { this.set(key,value.toString()) }
  child(key: string): State {
    const projection: FieldProjection | null = tracking == null ? null : tracking!.projection
    if (projection == null || projection.source !== this) this.read()
    if (this.children == null) this.children = new Map<string,State>()
    const children = this.children!
    if (!children.has(key)) { children.set(key,new State(this)); this.changed() }
    const child = children.get(key)
    if (projection != null && projection.source === this && projection.names.indexOf(key) < 0) {
      projection.names.push(key)
      projection.children.push(child)
    }
    return child
  }
  // Missing lists are common on leaf nodes. Observe the owning state so
  // later creation is noticed without allocating an empty list. A present
  // array still needs its own observation because callers can mutate it.
  hasRows(key: string): bool {
    this.read()
    const lists = this.lists
    return lists != null && lists.has(key) && this.rows(key).length > 0
  }
  rows(key: string): Array<State> {
    this.read()
    if (this.lists == null) this.lists = new Map<string,Array<State>>()
    const lists = this.lists!
    if (!lists.has(key)) { lists.set(key,new Array<State>()); this.changed() }
    const list = lists.get(key)
    const observer = tracking
    if (observer != null) observer.list(list)
    return list
  }
  send(action: string, arg: string = "", value: string = ""): void {
    if (tracking != null) tracking!.invalidate()
    const mount = currentMount
    const req = new Request(this,mount == null ? this.component : mount.module,
      new Event(action,arg,value),mount == null ? this.slotKey : mount.slot)
    req.recipient = mount
    if (routeEffect(req)) return
    effects.push(req)
  }
  dispatch(module: string, action: string, arg: string = "", value: string = ""): void {
    if (tracking != null) tracking!.invalidate()
    pending.push(new Request(this,module,new Event(action,arg,value),this.slotKey))
  }
}

export const pending = new Array<Request>()
export const effects = new Array<Request>()

export class Binding {
  constructor(public type: string, public action: string, public arg: string) {}
}

export class View {
  // Explicitly promise that this exact subtree, including its handlers and
  // descendants, is immutable from this point. Regular mutable Views always
  // retain their usual snapshot semantics.
  immutable: bool = false
  assumeImmutable(): View {
    if (this.tag == "fragment") {
      const kids = this.children
      if (kids != null) for (let i=0;i<kids.length;i++) kids[i].assumeImmutable()
    } else this.immutable = true
    return this
  }
  owner: State | null = null
  moduleName: string = ""
  slotKey: string = ""
  identity: string = ""
  attributes: Map<string,string> | null = null
  children: Array<View> | null = null
  handlers: Array<Binding> | null = null
  constructor(public tag: string, public classes: string = "", public text: string = "") {}
  add(view: View): View {
    if (this.children == null) this.children = new Array<View>()
    this.children!.push(view)
    return this
  }
  attr(name: string, value: string): View {
    if (this.attributes == null) this.attributes = new Map<string,string>()
    this.attributes!.set(name,value)
    return this
  }
  read(name: string): string {
    const attrs = this.attributes
    return attrs != null && attrs.has(name) ? attrs.get(name) : ""
  }
  id(value: string): View { return this.attr("id",value) }
  scrollTop(value: i32): View { return this.attr("data-eb-scroll-top",max(0,value).toString()) }
  // Bind to the scroll viewport itself. The application owns busy state,
  // so async success and failure can both finish the same refresh.
  pullToRefresh(action: string, refreshing: bool = false, arg: string = ""): View {
    return this.attr("data-eb-refresh","").attr("aria-busy",refreshing ? "true" : "false").on("refresh",action,arg)
  }
  key(value: string): View { this.identity = value; return this }
  style(css: string): View { return this.attr("style",css) }
  on(type: string, action: string, arg: string = ""): View {
    if (this.handlers == null) this.handlers = new Array<Binding>()
    this.handlers!.push(new Binding(type,action,arg))
    return this
  }
  cls(name: string, enabled: bool): View {
    if (enabled && name.length) this.classes += (this.classes.length ? " " : "") + name
    return this
  }
  icon(name: string, size: i32 = 16): View {
    return this.add(h("icon").attr("name",name).attr("width",size.toString()).attr("height",size.toString()).attr("aria-hidden","true"))
  }
}
export function h(tag: string, classes: string = "", text: string = ""): View {
  return new View(tag,classes,text)
}

// Render at the application root while open. The host scopes navigation
// and sends a cancel request on Escape or an optional backdrop press. The
// action owns closing the dialog, so it can also confirm unsaved work.
export function modal(label: string, content: View, onCancel: string, dismissOnBackdrop: bool = true): View {
  return h("div","eb-overlay")
    .attr("data-eb-modal",dismissOnBackdrop ? "dismiss" : "manual")
    .attr("role","dialog").attr("aria-modal","true").attr("aria-label",label)
    .attr("tabindex","-1").on("cancel",onCancel)
    .add(h("div","eb-dialog").style("max-height:calc(100vh - 32px);overflow-y:auto").add(content))
}

export class SheetAction {
  disabled: bool = false
  destructive: bool = false
  constructor(public label: string, public action: string, public arg: string = "") {}
}

// The caller owns visibility, just like modal(). Keep Cancel outside the
// scroll area and focus it first so Return never runs a destructive action.
export function actionSheet(label: string, actions: SheetAction[], onCancel: string, cancelLabel: string = "Cancel"): View {
  const list = h("div","eb-sheet-actions").add(h("h2","eb-sheet-title",label))
  for (let i=0;i<actions.length;i++) {
    const item = actions[i]
    const button = h("button","eb-sheet-action",item.label)
      .attr("type","button").cls("danger",item.destructive)
    if (item.disabled) button.attr("disabled","disabled")
    else button.on("click",item.action,item.arg)
    list.add(button)
  }
  const cancel = h("button","eb-sheet-action cancel",cancelLabel)
    .attr("type","button").attr("autofocus","").on("click",onCancel)
  return modal(label,h("div","eb-sheet-body").add(list).add(cancel),onCancel).cls("eb-sheet",true)
}

// The application may consume a request synchronously before it leaves WASM.
function forward(_: Request): bool { return false }
let routeEffect: (request: Request) => bool = forward
export function intercept(handler: (request: Request) => bool): void { routeEffect = handler }
