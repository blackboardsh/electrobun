// Host-side only. Hutch invokes this module from the selected devkit.
import { readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { dirname, resolve, sep } from 'node:path'
import { compile } from './compiler.js'

const [, , entry, output] = process.argv
if (!entry || !output) throw Error('Usage: hop-compiler.mjs <entry.ts> <main.wasm>')
const root = realpathSync(dirname(entry))
function localSource(name) {
  if (!/^(?:[\w-]+\/)*[\w.-]+\.ts$/.test(name) || name.split('/').includes('node_modules')) return null
  try {
    const path = realpathSync(resolve(root, name))
    if (!path.startsWith(root + sep)) return null
    return readFileSync(path, 'utf8')
  } catch (e) {
    if (e.code === 'ENOENT' || e.code === 'ENOTDIR') return null
    throw e
  }
}
try {
  const wasm = await compile(readFileSync(entry, 'utf8'), HOP_SDK, localSource, { native: true, optimize: true })
  const module = await WebAssembly.compile(wasm)
  if (!WebAssembly.Module.exports(module).some(x => x.kind === 'function' && x.name === 'start'))
    throw Error('A Hop desktop app must export function start(): void')
  writeFileSync(output, wasm)
} catch (err) {
  console.error(err.message)
  process.exitCode = 1
}
