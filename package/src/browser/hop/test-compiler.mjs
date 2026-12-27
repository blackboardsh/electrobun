import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { compile } from './compiler.js'

const work = mkdtempSync(join(tmpdir(), 'hop-compiler-'))
const compiler = join(work, 'compiler.mjs')
const output = join(work, 'main.wasm')
const entry = join(work, 'src/app.ts')
function run(...args) {
  const result = spawnSync(process.execPath, args, { cwd: work, encoding: 'utf8' })
  if (result.error) throw result.error
  return result
}
try {
  const build = run(join(import.meta.dirname, 'build-compiler.mjs'), compiler)
  assert.equal(build.status, 0, build.stderr)
  mkdirSync(join(work, 'src/util'), { recursive: true })
  const source = 'import { number } from "./util/foo"; export function start(): void {} export function test(): i32 { return number }'
  const helper = 'export const number: i32 = 42'
  writeFileSync(entry, source)
  writeFileSync(join(work, 'src/util/foo.ts'), helper)
  const result = run(compiler, entry, output)
  assert.equal(result.status, 0, result.stderr)
  const wasm = readFileSync(output)
  assert.deepEqual(wasm, Buffer.from(await compile({ 'main.ts': source, 'util/foo.ts': helper }, {}, undefined, { optimize: true })))
  assert.equal((await WebAssembly.instantiate(wasm)).instance.exports.test(), 42)

  function rejects(code, pattern, ...flags) {
    writeFileSync(entry, code)
    const fail = run(compiler, entry, output, ...flags)
    assert.equal(fail.status, 1)
    assert.match(fail.stderr, pattern)
    assert.deepEqual(readFileSync(output), wasm)
  }
  rejects('export function init(): void {}', /export function start/)
  rejects('export function start(): void { missing() }', /missing/)
  mkdirSync(join(work, 'src/node_modules/other'), { recursive: true })
  writeFileSync(join(work, 'src/node_modules/other/index.ts'), helper)
  rejects(source.replace('./util/foo', 'other'), /not found/i)
  if (process.platform !== 'win32') {
    writeFileSync(join(work, 'outside.ts'), helper)
    symlinkSync(join(work, 'outside.ts'), join(work, 'src/link.ts'))
    rejects(source.replace('./util/foo', './link'), /not found/i)
  }
  rejects(source, /export function run/, '--worker')
  rejects('import { window } from "electrobun"; export function run(): i32 { window("no"); return 0 }',
    /Unsupported Spark worker import hop.window/, '--worker')
  rejects(source, /Usage/, '--unrecognized')
  writeFileSync(entry, 'export function run(): i32 { return 19 }')
  const worker = run(compiler, entry, output, '--worker')
  assert.equal(worker.status, 0, worker.stderr)
  assert.equal((await WebAssembly.instantiate(readFileSync(output))).instance.exports.run(), 19)
  console.log('Hop devkit compiler and source resolution passed')
} finally {
  rmSync(work, { recursive: true, force: true })
}
