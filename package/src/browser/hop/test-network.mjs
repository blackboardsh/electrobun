import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { networkImports } from './network.js'

const sdk = Object.fromEntries(
  ['index.ts', 'thunder.ts', 'thumper.ts'].map((name) => [
    name,
    readFileSync(new URL('../../sdks/hop/' + name, import.meta.url), 'utf8'),
  ]),
)
const program = await compile(
  `
  import { httpRequest, httpStatus, httpText, httpRelease, signal, text } from "electrobun"
  export function start(): void {
    signal("id", httpRequest("POST", "https://example.org/api", "received", "café", "X-Test: request"))
  }
  export function received(id:i32): void {
    signal("status", httpStatus(id))
    text("response", httpText(id))
    httpRelease(id)
    signal("released", httpStatus(id))
  }
`,
  sdk,
)
const module = await WebAssembly.compile(program)
assert.throws(() => launch(module), /Unsupported import: hop.http/)
const invoke = launch(module, { assets: new Map(), files: new Map() })
const originalFetch = globalThis.fetch
const originalSelf = globalThis.self
try {
  let captured
  globalThis.fetch = async (url, init) => {
    captured = { url, init }
    return new Response('hello 🌏', { status: 201 })
  }
  const result = new Promise((resolve) => {
    globalThis.self = { postMessage: resolve }
  })
  const [{ value: id }] = invoke('start')
  assert.ok(id > 0)
  const { httpComplete } = await result
  assert.deepEqual(httpComplete, { handler: 'received', id })
  assert.equal(captured.url.href, 'https://example.org/api')
  assert.equal(captured.init.method, 'POST')
  assert.equal(captured.init.headers.get('x-test'), 'request')
  assert.equal(new TextDecoder().decode(captured.init.body), 'café')
  assert.equal(captured.init.credentials, 'omit')
  assert.equal(captured.init.referrerPolicy, 'no-referrer')
  assert.equal(captured.init.redirect, 'error')
  assert.equal(captured.init.mode, 'cors')
  assert.deepEqual(
    invoke(httpComplete.handler, [id]).map((c) => c.value),
    [201, 'hello 🌏', 0],
  )
  const complete = []
  const net = networkImports(
    null,
    (x) => x,
    (_, id) => complete.push(id),
  )
  const url = 'https://example.org/'
  for (const target of [
    'http://example.org/',
    'https://localhost/',
    'https://127.0.0.1/',
    'https://u:p@example.org/',
  ])
    assert.equal(net.httpRequest('GET', target, 'done', '', ''), 0)
  for (const header of ['HOST: other', 'Cookie: foo', 'X-Key: a\rb'])
    assert.equal(net.httpRequest('GET', url, 'done', '', header), 0)
  globalThis.fetch = async () => new Response(new Uint8Array(1048577))
  const ids = Array.from({ length: 8 }, () =>
    net.httpRequest('GET', url, 'done', '', ''),
  )
  assert.equal(net.httpRequest('GET', url, 'done', '', ''), 0)
  await new Promise((resolve) => setImmediate(resolve))
  assert.deepEqual(complete, ids)
  for (const id of ids) {
    assert.ok(id)
    assert.equal(net.httpStatus(id), 0)
    assert.equal(net.httpRead(id, 0, 0), 0)
    net.httpRelease(id)
  }
} finally {
  globalThis.fetch = originalFetch
  if (originalSelf) globalThis.self = originalSelf
  else delete globalThis.self
}
console.log(
  'Spark HTTP callback, UTF-8, size, concurrency, browser policy and Remix isolation passed',
)
