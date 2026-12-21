import { compile } from '../../../browser/hop/compiler.js'
import { writeFileSync } from 'node:fs'
const blend = `
export function blend(p: usize, n: usize, seed: u32): u32 {
  let a = seed
  for (let i: usize = 0; i < (n >> 2); i++)
    a = mix(a, load<u32>(p + 4 * i))
  return a
}
`
const local = `
export function search(p: usize, n: usize, query: u32): u32 {
  let needle = query, count: u32 = 0
  for (let i: usize = 0; i < n; i++) {
    let b = load<u8>(p + i)
    if (b == 10) {
      count += u32(needle == 0)
      needle = query
    } else if (u32(b | 32) == (needle & 255)) {
      needle >>= 8
    }
  }
  return count
}
function mix(a: u32, b: u32): u32 {
  return (a & b) + (((a ^ b) & 0xfefefefe) >>> 1)
}
`
const imports = `
@external("zig", "mix") declare function mix(a: u32, b: u32): u32
@external("zig", "blend") declare function batch(p: usize, n: usize, q: u32): u32
export function bulk(p: usize, n: usize, q: u32): u32 {
  return batch(p, n, q)
}
`
for (const [name, source] of Object.entries({ as: local, bridge: imports })) {
  const bytes = await compile(source + blend, {}, () => null, { optimize: true })
  writeFileSync(name + '.wasm', bytes)
}
