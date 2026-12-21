// Lazily computed signals. Reading one inside another tracks the dependency.
// Writes synchronously mark affected computations stale. The host schedules
// a single render at the end of the input event or service reply.
import { View, h } from "./ui"

let reader: Computation | null = null

class Source {
  consumers: Set<Computation> = new Set<Computation>()
  protected read(): void {
    const current = reader
    if (current == null || this.consumers.has(current)) return
    this.consumers.add(current)
    current.inputs.push(this)
  }
  protected invalidate(): void {
    const targets = this.consumers.values()
    for (let i = 0; i < targets.length; i++) targets[i].stale()
  }
}

export class Signal<T> extends Source {
  constructor(private value: T) { super() }
  get(): T { this.read(); return this.value }
  peek(): T { return this.value }
  set(value: T): void {
    if (value === this.value) return
    this.value = value
    this.invalidate()
  }
}

class Computation extends Source {
  inputs: Array<Source> = []
  protected dirty: bool = true
  protected computing: bool = false
  stale(): void {
    if (this.dirty) return
    this.dirty = true
    this.invalidate()
  }
  protected detach(): void {
    for(let i=0; i<this.inputs.length; i++) this.inputs[i].consumers.delete(this)
    this.inputs.length = 0
  }
  dispose(): void {
    this.detach()
    this.stale()
    this.consumers.clear()
  }
}

export abstract class Computed<T> extends Computation {
  private result!: T
  abstract compute(): T
  get(): T {
    if (this.computing) throw new Error("Cyclic computation")
    this.read()
    if (this.dirty) {
      this.detach()
      const caller = reader
      reader = this
      this.computing = true
      this.dirty = false
      this.result = this.compute()
      this.computing = false
      reader = caller
    }
    return this.result
  }
}

// Keyed child computations survive sorting. Removed children release
// subscriptions immediately instead of waiting for a signal to change.
export abstract class KeyedViews<T> {
  private rows: Map<string,Computed<View>> = new Map<string,Computed<View>>()
  abstract key(item: T): string
  abstract create(item: T): Computed<View>
  abstract update(row: Computed<View>, item: T): void
  render(items: Array<T>): View {
    const next = new Map<string,Computed<View>>()
    const fragment = h("fragment")
    for (let i=0; i<items.length; ++i) {
      const item = items[i], key = this.key(item)
      if (!key.length || next.has(key)) throw new Error("List items need distinct nonempty keys")
      const found = this.rows.has(key)
      const row = found ? this.rows.get(key) : this.create(item)
      if (found) this.update(row,item)
      next.set(key,row)
      fragment.add(row.get().key(key))
    }
    const keys = this.rows.keys()
    for (let i=0; i<keys.length; i++) if (!next.has(keys[i])) this.rows.get(keys[i]).dispose()
    this.rows = next
    return fragment
  }
  dispose(): void {
    const rows = this.rows.values()
    for(let i=0; i<rows.length; i++) rows[i].dispose()
    this.rows.clear()
  }
}
