import { Signal, Computed, KeyedViews } from "./reactive"
import { View, h } from "./ui"
const left = new Signal<i32>(1), right = new Signal<i32>(2), useLeft = new Signal<bool>(true)
class Value extends Computed<i32> {
  calls: i32 = 0
  compute(): i32 { this.calls++; return useLeft.get() ? left.get() : right.get() }
}
class Label extends Computed<View> {
  constructor(private text: string) { super() }
  compute(): View { return h("span","",this.text) }
}
class Rows extends KeyedViews<string> {
  key(item: string): string { return item }
  create(item: string): Computed<View> { return new Label(item) }
  update(row: Computed<View>,item: string): void {}
}
class Ratio extends Computed<f64> { compute(): f64 { return 0.125 } }
export function test(): void {
  assert(new Ratio().get() == 0.125)
  const c = new Value()
  assert(c.get()==1 && c.get()==1 && c.calls==1)
  right.set(3)
  assert(c.get()==1 && c.calls==1)
  useLeft.set(false)
  assert(c.get()==3 && c.calls==2)
  left.set(4)
  assert(c.get()==3 && c.calls==2)
  c.dispose()
  const rows = new Rows()
  const before = rows.render(["a","b"]).children!
  const after = rows.render(["b","c"]).children!
  assert(before[1]===after[0])
  rows.dispose()
}
