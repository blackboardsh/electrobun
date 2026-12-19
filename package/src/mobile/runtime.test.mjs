import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import vm from 'node:vm'

const bridge = readFileSync(new URL('bridge.js', import.meta.url), 'utf8')

for (const platform of ['ios', 'android']) {
  test(platform + ' private files, native RPC, share and lifecycle', async () => {
    const files = {}
    const events = []
    function start() {
      const window = new EventTarget()
      const request = text => { events.push(text); return 'ok' }
      const store = (text, data) => {
        if (data === null) delete files[text]
        else files[text] = data
        return true
      }
      if (platform === 'ios') {
        window.__sparkNative = true
        window.__sparkInitial = Buffer.from(JSON.stringify(files)).toString('base64')
        window.webkit = { messageHandlers: { spark: {
          async postMessage({ op, text, data }) {
            if (op === 'file') return store(text, data)
            assert.ok(['share', 'dispatch'].includes(op))
            return request(text)
          },
        } } }
      } else {
        window.SparkHost = { snapshot: () => JSON.stringify(files),
          hasNative: () => true, share: request, request, store }
      }
      vm.runInNewContext(bridge, { window, CustomEvent, atob, btoa, TextDecoder, TextEncoder })
      return window
    }
    const host = start()
    const api = host.electrobunMobile
    assert.equal(await api.dispatch('💡'), 'ok')
    await assert.rejects(api.dispatch('bad\0input'))
    await assert.rejects(api.dispatch('😅'.repeat(16385)))
    api.shareText('Shared')
    host.__sparkLifecycle(true)
    host.__sparkLifecycle(true)
    host.__sparkLifecycle(false)
    assert.deepEqual(events, ['start', '💡', 'Shared', 'pause', 'resume'])
    assert.equal(api.writeTextFile('notes/1', 'é ✨'), true)
    for (const path of ['../private', '/root', 'a/./b', 'notes/1/sub', 'notes', 'a\\b'])
      assert.equal(api.writeTextFile(path, 'x'), false)
    const restored = start().electrobunMobile
    assert.equal(restored.readTextFile('notes/1'), 'é ✨')
    assert.equal(restored.removeFile('notes/1'), true)
    assert.equal(start().electrobunMobile.readTextFile('notes/1'), null)
  })
}

// Set MOBILE_PLAYWRIGHT to the installed playwright module path to exercise
// actual touch events in both engines without requiring the native SDKs.
test('packaged Spark GPU UI accepts touch, text and lifecycle events', {
  skip: !process.env.MOBILE_PLAYWRIGHT,
}, async t => {
  const playwright = createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT)
  const dir = mkdtempSync(join(tmpdir(), 'mobile-runtime-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const kit = join(dir, 'sdk')
  execFileSync(process.execPath, [join(import.meta.dirname, 'stage.mjs'), kit])
  writeFileSync(join(kit, 'android.mjs'), `
    import {cpSync} from "node:fs"
    export function build({assets, out}) { cpSync(assets, out, {recursive:true}) }
  `)
  writeFileSync(join(dir, 'main.ts'), `
    import { window, setValue, value, shareText, readTextFile, writeTextFile,
      httpRequest, httpStatus, httpRelease } from "electrobun"
    export function start(): void {
      window("Test")
      const text = readTextFile("note")
      setValue("field", text === null ? "Hello" : text)
    }
    export function save(): void {
      writeTextFile("note", value("field"))
      shareText(value("field"))
    }
    export function onSuspend(): void { shareText("Paused") }
    export function onResume(): void { httpRequest("GET", "https://test.invalid/", "result") }
    export function result(id: i32): void { shareText("HTTP " + httpStatus(id).toString()); httpRelease(id) }
  `)
  writeFileSync(join(dir, 'view.html'), '<input id="field"><button onclick={save}>Save</button>')
  writeFileSync(join(dir, 'style.css'), 'body{margin:0} input,button{display:block;width:300px;height:60px}')
  const out = join(dir, 'output')
  execFileSync(process.execPath, [join(kit, 'build.mjs'), 'android', join(dir, 'main.ts'),
    join(dir, 'view.html'), out, 'Test', 'dev.test.app', '1.0.0'])
  for (const engine of ['webkit', 'chromium']) await t.test(engine, async t => {
    const browser = await playwright[engine].launch()
    t.after(() => browser.close())
    const page = await browser.newPage({ isMobile:true, hasTouch:true, viewport:{width:390,height:844} })
    page.setDefaultTimeout(5000)
    await page.context().route('https://test.invalid/**', route =>
      route.fulfill({status:200, headers:{'Access-Control-Allow-Origin':'*'}, body:'ok'}))
    await page.addInitScript(() => {
      window.sent = []
      window.SparkHost = {
        hasNative: () => false,
        snapshot: () => sessionStorage.files || '{}',
        store(name, data) { sessionStorage.files = JSON.stringify({[name]:data}); return true },
        share(text) { window.sent.push(text) },
      }
    })
    await page.goto('file://' + join(out, 'index.html'))
    await page.waitForFunction(() => window.__electrobunMobileReady)
    await page.touchscreen.tap(180, 30)
    assert.equal(await page.evaluate(() => document.activeElement.tagName), 'TEXTAREA')
    await page.keyboard.insertText(' Spark')
    await page.touchscreen.tap(120, 90)
    await page.waitForFunction(() => window.sent.length)
    assert.deepEqual(await page.evaluate(() => window.sent), ['Hello Spark'])
    await page.reload()
    await page.waitForFunction(() => window.__electrobunMobileReady)
    await page.touchscreen.tap(120, 90)
    await page.evaluate(() => { window.__sparkLifecycle(true); window.__sparkLifecycle(false) })
    await page.waitForFunction(() => window.sent.length === 3)
    assert.deepEqual(await page.evaluate(() => window.sent), ['Hello Spark', 'Paused', 'HTTP 200'])
  })
})
