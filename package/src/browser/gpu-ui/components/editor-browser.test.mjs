// Public codeEditor() integration. Serve only the SDK fixture in a fresh,
// intercepted Playwright context. Clipboard events use an in-memory DataTransfer.
// Set SPARK_BROWSER_OUT and ELECTROBUN_TEST_PLAYWRIGHT to require both engines.
import assert from 'node:assert/strict'
import { existsSync } from 'node:fs'
import { createRequire } from 'node:module'
import { resolve } from 'node:path'
import { test } from 'node:test'

const require = createRequire(import.meta.url)
const kit = process.env.SPARK_BROWSER_OUT
let playwright = process.env.ELECTROBUN_TEST_PLAYWRIGHT || process.env.DASH_BROWSER_SMOKE_PLAYWRIGHT
if (!playwright) {
  try { playwright = require.resolve('playwright') } catch {}
}
const origin = 'https://editor.test'
async function routeFixture(route) {
  const {origin:from, pathname} = new URL(route.request().url())
  if (from !== origin) return route.abort()
  if (pathname === '/') return route.fulfill({
    contentType:'text/html',
    body:'<!doctype html><style>html,body,main{margin:0;width:100%;height:100%}</style><main></main>',
  })
  if (pathname === '/ui.wasm')
    return route.fulfill({path:resolve(kit, 'ui.wasm'), contentType:'application/wasm'})
  if (pathname === '/code.ttf')
    return route.fulfill({path:resolve(import.meta.dirname, 'JetBrainsMono-Regular.ttf'), contentType:'font/ttf'})
  if (pathname === '/gpu-ui/components/ime-fixture.mjs')
    return route.fulfill({path:resolve(import.meta.dirname, 'ime-fixture.mjs'), contentType:'text/javascript'})
  if (/^\/(?:gpu-ui(?:\/components)?|hop)\/[a-z-]+\.js$/.test(pathname))
    return route.fulfill({path:resolve(import.meta.dirname, '../..', pathname.slice(1)), contentType:'text/javascript'})
  return route.abort()
}

async function mount(source) {
  const {codeEditor} = await import('/gpu-ui/components/editor.js')
  const {loadUI, mountUI} = await import('/gpu-ui/components/surface.js')
  const runtime = await loadUI(location.href, {cpu:true, fontName:'code.ttf'})
  const events = []
  const editor = codeEditor('code', () => events.push(editor.value()))
  const host = mountUI(document.querySelector('main'), runtime, {
    html:editor.html + '<input id="other">',
    css:editor.css + 'body{margin:0}#code{display:block;width:100%;height:160px;padding:0;border:0}',
    actions:editor.actions,
    fonts:{Code:runtime.font},
    error:e => { throw e },
  })
  editor.attach(host)
  editor.load(source, 'typescript')
  editor.focus()
  window.fixture = {editor, host, events, runtime}
}
const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())))
function snapshot() {
  const {editor, host, events} = window.fixture
  const {ui} = host
  const rect = ui.imeRect()
  return {
    value:editor.value(), position:editor.position(), bounds:host.bounds('#code'),
    focused:ui.focusedNode() === host.node('#code'), inputs:events.length, last:events.at(-1),
    ime:rect ? Array.from(new Float32Array(ui.memory.buffer, rect, 4)) : null,
  }
}
function clipboard([type, value]) {
  const data = new DataTransfer()
  if (type === 'paste') data.setData('text/plain', value)
  const event = new Event(type, {bubbles:true, cancelable:true})
  Object.defineProperty(event, 'clipboardData', {value:data})
  document.activeElement.dispatchEvent(event)
  return event.defaultPrevented ? data.getData('text/plain') : null
}

for (const name of ['webkit', 'chromium']) test(name + ' codeEditor keyboard, selection, clipboard, layout and history',
  {skip:!kit || !playwright}, async t => {
    const engine = require(playwright)[name]
    if (!existsSync(engine.executablePath()) && !process.env.ELECTROBUN_TEST_PLAYWRIGHT)
      return t.skip('Browser not installed')
    const browser = await engine.launch({headless:true})
    try {
      const page = await browser.newPage({viewport:{width:520,height:260}, serviceWorkers:'block'})
      const errors = []
      page.on('pageerror', e => errors.push(String(e)))
      await page.context().route('**/*', routeFixture)
      await page.goto(origin)
      const head = '  a🐇', tail = 'β\r\nthird'
      const source = head + '\r\n' + tail
      await page.evaluate(mount, source)
      const read = () => page.evaluate(snapshot)
      const press = name => page.keyboard.press(name)
      const settle = () => page.evaluate(frame)
      await settle()
      assert.deepEqual((await read()).position, {line:1, column:1, lines:3, caret:0, top:0, selections:1})
      await press('End')
      assert.equal((await read()).position.caret, Buffer.byteLength(head))
      await press('Shift+ArrowRight')
      assert.equal(await page.evaluate(clipboard, ['copy']), '\r\n')
      await press('ArrowRight')
      await press('Backspace')
      assert.equal((await read()).value, head + tail)
      await press('Control+z')
      assert.equal((await read()).value, source)
      await settle()
      await page.mouse.click(390, 9)
      await press('Enter')
      const changed = await read()
      assert.equal(changed.value, head + '\r\n  \r\n' + tail)
      assert.equal(changed.last, changed.value)
      assert.equal(changed.inputs, 3)
      await press('Control+z')
      await page.evaluate(clipboard, ['paste', '雪\nsun'])
      assert.equal((await read()).value, head + '雪\r\nsun\r\n' + tail)
      await press('Control+z')
      await page.keyboard.insertText('β\nπ')
      assert.equal((await read()).value, head + 'β\r\nπ\r\n' + tail)
      await press('Control+z')
      assert.equal((await read()).value, source)

      // Loading another document resets undo and scroll. Page navigation
      // and selection must keep working when the viewport becomes narrower.
      const row = '  const answer = 42;\r\n'
      const long = row.repeat(40)
      await page.evaluate(value => window.fixture.editor.load(value, 'typescript'), long)
      await settle()
      await press('Control+z')
      assert.equal((await read()).value, long)
      // Command targets the line boundary. Option targets the next
      // word on macOS. Other platforms use Control for word motion.
      await press('Meta+ArrowRight')
      assert.equal((await read()).position.caret, row.length - 2)
      await press('Meta+Backspace')
      assert.equal((await read()).value, '\r\n' + row.repeat(39))
      await press('Meta+z')
      assert.equal((await read()).value, long)
      await press('Meta+ArrowLeft')
      assert.equal((await read()).position.caret, 0)
      const mac = await page.evaluate(() => /Mac|iPhone|iPad|iPod/.test(navigator.platform))
      const word = mac ? 'Alt' : 'Control'
      await press(word + '+ArrowRight')
      assert.equal((await read()).position.caret, 7)
      await press(word + '+Backspace')
      assert.equal((await read()).value, '   answer = 42;\r\n' + row.repeat(39))
      await press('Control+z')
      await press('Home')
      await press('PageDown')
      await settle()
      const first = await read()
      assert.equal(first.position.line, 7)
      assert.ok(first.position.top > 0)
      await page.setViewportSize({width:300, height:240})
      await settle()
      const resized = await read()
      assert.ok(resized.bounds[2] < first.bounds[2])
      assert.equal(resized.position.caret, first.position.caret)
      assert.ok(resized.ime[1] >= 0 && resized.ime[1] < resized.bounds[3])
      await press('Shift+PageUp')
      assert.equal(await page.evaluate(clipboard, ['copy']), row.repeat(6))
      await press('Tab')
      assert.ok((await read()).focused)
      assert.notEqual((await read()).value, long)
      await press('Control+z')
      assert.equal((await read()).value, long)
      await press('Escape')
      await press('Tab')
      assert.ok(await page.evaluate(() => window.fixture.host.ui.focusedNode() === window.fixture.host.node('#other')))
      // The Spark dispatcher shares these shortcuts but exposes only
      // the four DOM modifiers to its DSP1 guest.
      await page.evaluate(async () => {
        const {runtime, host} = window.fixture
        host.dispose()
        const {imeFixture} = await import('/gpu-ui/components/ime-fixture.mjs')
        const fields = [['code', 'textarea', {'data-code-editor':'', 'data-key-only':'', value:'alpha beta\r\nsecond'}]]
        window.guest = await imeFixture(document.querySelector('main'), runtime, fields,
          'textarea{width:280px;height:120px;white-space:pre}')
        window.guest.spark.surface.focus('#code')
      })
      await settle()
      await press('Meta+Home')
      assert.equal(await page.evaluate(clipboard, ['copy']), 'alpha beta\r\n')
      assert.equal(await page.evaluate(clipboard, ['cut']), 'alpha beta\r\n')
      assert.equal(await page.evaluate(() => window.guest.spark.surface.field('#code')), 'second')
      await press('Control+z')
      assert.equal(await page.evaluate(() => window.guest.spark.surface.field('#code')), 'alpha beta\r\nsecond')
      await press('Meta+ArrowRight')
      await press(word + '+Backspace')
      assert.deepEqual(await page.evaluate(() => {
        const {spark, inputs} = window.guest
        const value = spark.surface.field('#code')
        const mods = inputs.find(e => e.key === 'Backspace')?.mods
        spark.dispose()
        return {value, mods}
      }), {value:'alpha \r\nsecond', mods:mac ? 4 : 2})
      assert.deepEqual(errors, [])
    } finally {
      await browser.close()
    }
  })
