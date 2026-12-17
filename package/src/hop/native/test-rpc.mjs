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

const measure = vm.runInNewContext(source + '\nmeasureWebview', {
  window: {},
  getComputedStyle: el => el,
  document: { querySelectorAll(selector) {
    assert.equal(selector, '.overlay')
    return [
      {visibility:'hidden', getClientRects() { throw Error('hidden element') }},
      {visibility:'visible', getClientRects: () => [
        {left:9.5, top:9, right:41.3, bottom:60.3},
        {left:200, top:60, right:300, bottom:100},
        {left:105, top:80, right:111, bottom:120},
      ]},
    ]
  }},
})
const slot = {getBoundingClientRect: () => ({left:10, top:48, right:110, bottom:100})}
assert.equal(measure(slot), '10,48,100,52;[]')
assert.equal(measure(slot, '.overlay'), '10,48,100,52;[{"x":0,"y":0,"width":32,"height":13},{"x":95,"y":32,"width":5,"height":20}]')
console.log('Spark DOM layout checks passed')
