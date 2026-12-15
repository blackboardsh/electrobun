import { readFileSync, writeFileSync } from 'node:fs'
import { compile } from '../../browser/hop/compiler.js'
import { launch } from '../../browser/hop/guest.js'
const read = (p) =>
  readFileSync(new URL('../../sdks/hop/' + p, import.meta.url), 'utf8')
const sdk = read('index.ts'),
  starter = read('starter/main.ts').replace(/^.*from "\.\/cube".*$/gm, '').replace('  setup()', '')
for (const [name, src] of Object.entries({
  hello: starter,
  compute:
    starter +
    `
 export function work():i32{
 let n:i32=7
 for(let i=0;i<1000000;i++)n=n*1664525+1013904223
 return n
 }`,
  loop: starter.replace('count += 1', 'while(true){}'),
})) {
  const bytes = await compile(src, sdk)
  writeFileSync(name + '.wasm', bytes)
  if (name === 'hello') {
    const guest = launch(await WebAssembly.compile(bytes))
    for (const event of ['start', 'bump', 'toggleDark', 'reset'])
      console.log(event, guest(event))
  }
}
// Distinguish pure Wasm JIT results from the actual imported Hop program.
writeFileSync(
  'pure.wasm',
  await compile(
    `
export function work():i32{
 let n:i32=7
 for(let i=0;i<1000000;i++)n=n*1664525+1013904223
 return n
}`,
    sdk,
  ),
)
