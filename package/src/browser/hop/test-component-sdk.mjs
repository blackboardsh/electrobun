// Run the SDK's AssemblyScript tests inside one guest, using the compiler
// and module resolver that ship in the Spark browser kit.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { componentSDK } from './sdk-files.js'

const suites = ['async', 'json', 'reactive', 'reconcile']
const sources = Object.fromEntries([...componentSDK, ...suites.map(name => name + '.test.ts')].map(file =>
  [file, readFileSync(new URL('../../sdks/hop/' + file, import.meta.url), 'utf8')]))
const bytes = await compile({
  ...sources,
  'main.ts': `
    export { run as asyncSuite } from "./async.test"
    export { run as jsonSuite } from "./json.test"
    export { test as reactiveSuite } from "./reactive.test"
    export { test as reconcileSuite } from "./reconcile.test"
  `,
}, {})
let current = 'initialization'
const { instance } = await WebAssembly.instantiate(bytes, { env: {
  abort(_message, _file, line, column) {
    assert.fail(`Spark ${current} assertion failed at ${line}:${column}`)
  },
} })
for (const name of suites) {
  current = name
  instance.exports[name + 'Suite']()
  console.log(`Spark ${name} suite passed`)
}
