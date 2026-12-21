import { readFileSync } from 'node:fs'
const data = new TextEncoder().encode(
  Array.from(
    { length: 8192 },
    (_, i) =>
      'projects/' +
      i.toString(36) +
      '/' +
      ['src', 'docs', 'test', 'build', 'assets'][i % 5] +
      '/File' +
      i +
      '.ts\n',
  ).join(''),
)
let zig,
  functions = {}
for (const lang of ['zig', 'rust', 'as', 'bridge']) {
  const e = (
    await WebAssembly.instantiate(readFileSync(lang + '.wasm'), {
      zig,
      env: {
        abort() {
          throw Error()
        },
      },
    })
  ).instance.exports
  if (!zig) zig = e
  const p = e.memory.grow(Math.ceil(data.length / 65536)) * 65536
  new Uint8Array(e.memory.buffer, p, data.length).set(data)
  functions[lang] = { ...e, p }
}
console.log(
  data.length,
  'bytes. Times in microseconds, sorted samples 3, 8 (median), 13 of 15.',
)
for (const task of ['search', 'blend']) {
  let tests = Object.entries(functions)
    .filter(([l]) => l != 'bridge' || task == 'blend')
    .map(([l, e]) => [l, e[task], e.p])
  if (task == 'blend')
    tests.push(['bulk', functions.bridge.bulk, functions.zig.p])
  const seed = (i) =>
    task == 'search'
      ? [0x637273, 0x736574, 0x6c6966][i % 3]
      : Math.imul(i, 2654435761)
  for (let i = 0; i < 100; i++)
    if (
      new Set(tests.map(([, fn, p]) => fn(p, data.length, seed(i)))).size != 1
    )
      throw Error('mismatch')
  let samples = {},
    sink = 0
  for (let s = 0; s < 15; s++) {
    tests.push(tests.shift())
    for (const [l, fn, p] of tests) {
      const start = performance.now()
      for (let i = 0; i < 40; i++) sink += fn(p, data.length, seed(i + s))
      ;(samples[l] ??= []).push((1000 * (performance.now() - start)) / 40)
    }
  }
  for (const [lang, t] of Object.entries(samples))
    console.log(
      task,
      lang,
      t
        .sort((a, b) => a - b)
        .filter((_, i) => [2, 7, 12].includes(i))
        .map(Math.round)
        .join(' '),
    )
  console.log(sink)
}
