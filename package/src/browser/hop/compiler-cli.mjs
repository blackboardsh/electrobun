// Host-side only. Hutch invokes this module from the selected devkit.
import { readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { dirname, resolve, sep } from 'node:path'
import { compile } from './compiler.js'

const [, , entry, output, mode] = process.argv
const worker = mode === '--worker'
if (!entry || !output || (mode !== undefined && !worker) || process.argv.length > 5)
  throw Error('Usage: hop-compiler.mjs <entry.ts> <main.wasm> [--worker]')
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
  const required = worker ? 'run' : 'start'
  if (!WebAssembly.Module.exports(module).some(x => x.kind === 'function' && x.name === required))
    throw Error(worker ? 'A Spark worker must export function run(): i32' : 'A Hop desktop app must export function start(): void')
  if (worker) {
    const allowed = new Set(['readStdin', 'writeStdout', 'writeStderr', 'argCount', 'readArg'])
    for (const item of WebAssembly.Module.imports(module)) {
      if (item.kind === 'function' && ((item.module === 'hop' && allowed.has(item.name)) ||
          (item.module === 'env' && item.name === 'abort'))) continue
      throw Error('Unsupported Spark worker import ' + item.module + '.' + item.name)
    }
  }
  writeFileSync(output, wasm)
} catch (err) {
  console.error(err.message)
  process.exitCode = 1
}
