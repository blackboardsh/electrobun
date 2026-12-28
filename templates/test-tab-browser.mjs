// Run the real tab model, desktop bindings and Thunder scene offline.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const files = (base, names) => Object.fromEntries(names.map(name => [name, read(base + name)]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thunder.ts', 'thumper.ts'])
const source = files('./spark-multitab-browser/', ['main.ts', 'artwork.ts'])
const module = await WebAssembly.compile(await compile(source, sdk, undefined, { optimize: true }))
const invoke = launch(module, { reader: true })
const fields = new Map()
const signals = new Map()
const window = { flags: 3, frame: [30, 20, 1400, 936], content: [0, 0, 1400, 900] }
const windows = new Map([[0, window]])
const random = 'https://en.wikipedia.org/wiki/Special:Random'
const article = 'https://en.wikipedia.org/wiki/Water'
const draft = text => fields.set('address', new TextEncoder().encode(text))
const address = () => new TextDecoder().decode(fields.get('address'))

function call(name, args = [], event) {
  const commands = invoke(name, args, fields, { handles: { latest: 0, windows, event } })
  for (const c of commands) if (c.kind === 'signal') signals.set(c.name, c.value)
  return commands
}
const views = (name, args) => call(name, args).filter(c => c.kind === 'browserView').map(c => c.value)
const view = (name, op, args) => views(name, args).find(c => c.op === op)
const navigated = (id, detail) => call('pageEvent', [id], { id, name: 'did-navigate', detail })
const frame = (reduced = false) => call('frame', [.04, 1.75, 0, 0, 0, 0, 0, 0, 1376, 788, +reduced, 1376, 788])
  .find(c => c.kind === 'frame')?.value

assert.deepEqual(views('start'), [])
assert.deepEqual(views('mounted'), [])
assert.equal(signals.get('startPage'), 1)
assert.equal(signals.get('count'), 1)
const initial = frame()
assert.ok(initial.draws.length && initial.updates.some(update => update.pixels))
const moving = frame()
assert.equal(moving.updates.length, 0, 'reuse textures')
assert.notDeepEqual(moving.draws, initial.draws)
call('toggleMotion')
assert.deepEqual(frame().draws, frame().draws)
call('toggleMotion')
assert.deepEqual(frame(true).draws, frame(true).draws)
assert.equal(signals.get('paused'), 1)
frame(false)
assert.equal(signals.get('paused'), 0)

for (const invalid of ['', 'http://example.org', 'file:///notes.txt', 'not a URL', 'https://', 'https://user@example.org']) {
  draft(invalid)
  assert.deepEqual(views('go'), [])
  assert.equal(signals.get('invalid'), 1)
}
call('editAddress')
assert.equal(signals.get('invalid'), 0)
assert.deepEqual(views('restore'), [])
draft('unfinished')
assert.deepEqual(views('add'), [])
assert.equal(address(), '')
views('first')
assert.equal(address(), 'unfinished')
const opened = views('randomArticle')
assert.equal(opened.find(c => c.op === 0).text, random)
assert.equal(opened.find(c => c.op === 1).text, '0,100,1400,800')
assert.equal(signals.get('startPage'), 0)
assert.equal(frame(), undefined, 'no hidden animation behind a page')
navigated(1, article)
assert.equal(address(), article)
assert.equal(signals.get('loading'), 0)
assert.deepEqual(view('toggleMenu', 28).mask, [[0, 0, 228, 208]])
window.content = [0, 0, 960, 620]
const resize = views('windowEvent', [0, 6])
assert.equal(resize.find(c => c.op === 1).text, '0,100,960,520')
assert.deepEqual(resize.find(c => c.op === 28).mask, [[0, 0, 228, 208]])
assert.deepEqual(view('bookmark', 28).mask, [])
assert.equal(signals.get('pinned'), 1)
assert.equal(call('copyLink').find(c => c.kind === 'clipboardWriteText').name, article)

// A late redirect in a hidden tab must never replace an unfinished draft.
draft('keep typing')
assert.equal(view('second', 7).param, 1)
assert.equal(address(), '')
assert.equal(frame().updates.length, 0)
navigated(1, 'https://en.wikipedia.org/wiki/Rain')
assert.equal(address(), '')
assert.equal(view('restore', 0).text, article)
draft('HTTPS://example.org/help')
assert.equal(view('go', 2).text, 'https://example.org/help')
assert.equal(signals.get('noBack'), 0)
assert.equal(view('prev', 3).id, 2)
navigated(2, article)
assert.equal(signals.get('noForward'), 0)
assert.equal(view('next', 4).id, 2)
assert.equal(view('refresh', 5).id, 2)
assert.ok(!views('first').some(c => c.op === 0))
assert.equal(address(), 'keep typing')
assert.equal(view('closeTab', 6).id, 1)
assert.equal(view('closeTab', 6).id, 2)
assert.equal(signals.get('count'), 1)
assert.equal(signals.get('startPage'), 1)
assert.equal(address(), '')

for (let i = 1; i < 16; i++) assert.deepEqual(views('add'), [])
assert.equal(signals.get('counter'), '16 / 16')
assert.deepEqual(views('add'), [])
assert.equal(signals.get('count'), 16)
assert.match(signals.get('notice'), /Close a tab/)
views('first')
assert.equal(signals.get('counter'), '14 / 16')
views('third')
assert.equal(signals.get('counter'), '15 / 16')
assert.equal(view('home', 0).text, 'https://electrobun.dev/')
console.log('Tab Browser passed sunset motion, local tabs, navigation, drafts, menu masks, pinning and the tab limit')
