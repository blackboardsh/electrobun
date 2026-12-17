import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import vm from 'node:vm'

const packets = []
const context = { window: {}, setTimeout, clearTimeout, post(name, packet) {
  assert.equal(name, 'rpc')
  packets.push(packet)
}}
const source = readFileSync(new URL('./rpc.js', import.meta.url), 'utf8')
const rpc = vm.runInNewContext(source + '\nrpc', context)
const receive = context.window.__sparkDeliverRpc
const first = rpc.request('text', 'quote:\n"東京"')
const second = rpc.request('ready', true)
assert.deepEqual(packets.splice(0), ['q1:text:squote:\n"東京"', 'q2:ready:b1'])
await receive('r2:b0')
await receive('r1:scorrelated')
assert.deepEqual(await Promise.all([first, second]), ['correlated', false])
await assert.rejects(rpc.request('timeout', false, 10), /timeout/)
await receive('r3:slate')
await assert.rejects(rpc.request('invalid name', false), /invalid-method/)
await assert.rejects(rpc.request('invalid', 2147483648), /invalid-value/)
await assert.rejects(rpc.request('invalid', '\0'), /invalid-value/)
await assert.rejects(rpc.request('long', 'a'.repeat(4000)), /too-large/)
rpc.handle('throws', () => { throw Error('private error') })
await receive('q20:throws:i3')
assert.equal(packets.pop(), 'e20:handler-error')
const stop = rpc.handle('sum', async n => n + 1)
await receive('q22:sum:i21')
assert.equal(packets.pop(), 'r22:i22')
stop()
await receive('q23:sum:i21')
assert.equal(packets.pop(), 'e23:unknown-method')
console.log('Spark RPC page checks passed')
