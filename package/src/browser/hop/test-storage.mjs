import { strict as assert } from 'node:assert'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = {
  'index.ts': readFileSync(
    new URL('../../sdks/hop/index.ts', import.meta.url),
    'utf8',
  ),
}
const mod = await WebAssembly.compile(
  await compile(
    {
      'main.ts': `
import { writeTextFile, readTextFile, readFile, writeFile, listFiles, removeFile, fileExists } from "electrobun"

export function start(): void {
  assert(!writeTextFile("../escaped", "oops"))
  assert(!writeTextFile("/absolute", "oops"))
  assert(!writeTextFile("notes//bug", "oops"))
  assert(!writeTextFile("C:\\\\windows", "oops"))
  assert(!fileExists("missing"))
  assert(readFile("missing") == null)
  assert(writeTextFile("notes/first", "🐇"))
  assert(writeTextFile("notes/second", ""))
  assert(writeFile("binary", Uint8Array.wrap(String.UTF8.encode("test"), 1, 2)))
  assert(readTextFile("binary") == "es")
  assert(!writeTextFile("binary/invalid", ""))
  assert(!writeTextFile("notes", ""))
}

export function restart(): void {
  assert(listFiles("notes").join(",") == "first,second")
  assert(listFiles().join(",") == "binary")
  assert(readTextFile("notes/first") == "🐇")
  assert(readTextFile("notes/second") == "")
  assert(removeFile("notes/first"))
  assert(!removeFile("notes/first"))
  assert(!fileExists("notes/first"))
}
`,
    },
    sdk,
  ),
)
assert.throws(() => launch(mod), /Unsupported import: hop.file/)
const files = new Map()
for (const event of ['start', 'restart']) {
  const commands = launch(mod, { files: structuredClone(files) })(event)
  for (const { kind, name, value } of commands) {
    assert.equal(kind, 'file')
    if (value === null) files.delete(name)
    else files.set(name, value)
  }
}
assert.deepEqual([...files.keys()], ['notes/second', 'binary'])
console.log('Spark private storage, restart and Remix isolation passed')
