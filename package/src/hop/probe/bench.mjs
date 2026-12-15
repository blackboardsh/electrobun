import { spawnSync } from 'node:child_process'
import { statSync } from 'node:fs'
import assert from 'node:assert/strict'

const runners = ['./zig-out/bin/hop-zwasm', './hop-wamr']
function run(exe, ...args) {
  const result = spawnSync(exe, args, { encoding: 'utf8', timeout: 5000 })
  if (result.error) throw result.error
  assert.equal(result.status, 0, result.stderr)
  return Object.fromEntries(
    Array.from(result.stderr.matchAll(/(\w+_ns)=(\d+)/g), ([, name, v]) => [
      name,
      Number(v),
    ]),
  )
}
function median(values) {
  assert.ok(values.every((v) => v > 0))
  return values.sort((a, b) => a - b)[Math.floor(values.length / 2)]
}
const samples = new Map(runners.map((exe) => [exe, []]))
for (const exe of runners) {
  run(exe, 'hello.wasm')
  const trap = spawnSync(exe, ['loop.wasm'], {
    encoding: 'utf8',
    timeout: 5000,
  })
  assert.equal(trap.status, 1, String(trap.error ?? trap.stderr))
  assert.match(trap.stderr, /OutOfFuel|instruction limit exceeded/)
}
const pure = './zig-out/bin/pure'
const jit = []
for (let i = 0; i < 11; i++) {
  for (const exe of runners) {
    const { start_ns, event_ns } = run(exe, 'hello.wasm')
    const { work_ns } = run(exe, 'compute.wasm', 'compute')
    samples.get(exe).push({ start_ns, event_ns, work_ns })
  }
  jit.push(run(pure).pure_ns)
}
for (const [exe, rows] of samples) {
  const med = (k) => median(rows.map((row) => row[k]))
  console.log(exe, {
    bytes: statSync(exe).size,
    start_us: med('start_ns') / 1e3,
    event_ns: med('event_ns'),
    compute_ms: med('work_ns') / 1e6,
  })
}
console.log('No imports, zwasm JIT only', {
  bytes: statSync(pure).size,
  compute_ms: median(jit) / 1e6,
})
