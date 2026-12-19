import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import test from 'node:test'
import { pathToFileURL } from 'node:url'
import { webviewDocument } from './webview.mjs'

function temporary(t) {
  const dir = mkdtempSync(join(tmpdir(), 'mobile templates '))
  t.after(() => rmSync(dir, { recursive:true, force:true }))
  return dir
}

test('native webviews install their bridge before scripts and can own readiness', async t => {
  const html = join(temporary(t), 'index.html')
  writeFileSync(html, '<script>app()</script>')
  await assert.rejects(webviewDocument(html,null), /document head/)
  writeFileSync(html, '<html data-native-ready><head><script>app()</script></head></html>')
  const page = await webviewDocument(html,null)
  assert.ok(page.indexOf('window.electrobunMobile =') > 0)
  assert.ok(page.indexOf('window.electrobunMobile =') < page.indexOf('app()'))
  assert.doesNotMatch(page, /Spark ready/)
  assert.match(page, /frame-src 'none'/)
})

test('the staged mobile SDK builds GPU UI and webview-first templates', async t => {
  const dir = temporary(t)
  const kit = join(dir, 'sdk')
  execFileSync(process.execPath, [join(import.meta.dirname, 'stage.mjs'), kit])
  writeFileSync(join(kit, 'android.mjs'), `
    import {cpSync} from "node:fs"
    export function build({assets, out}) { cpSync(assets, out, {recursive:true}) }
  `)
  for (const slug of ['notes', 'kitchen-sink', 'webview']) {
    const app = resolve(import.meta.dirname, '../../../templates/spark-mobile-' + slug)
    const mobile = slug === 'webview' ? { webview:'index.html' } : {}
    execFileSync(process.execPath, [join(kit,'build.mjs'), 'android', join(app,'main.ts'),
      join(app,'view.html'), join(dir,slug), 'Test', 'dev.test.app', '1.0.0',
      JSON.stringify({mobile})], {cwd:app})
    const html = readFileSync(join(dir,slug,'index.html'), 'utf8')
    assert.match(html, /window.electrobunMobile =/)
    assert.match(html, /Spark ready/)
    if (mobile.webview) {
      assert.match(html, /<title>Tea Timer<\/title>/)
      assert.doesNotMatch(html, /Roboto-Subset.ttf|ui.wgsl/)
    }
  }
  if (!process.env.MOBILE_PLAYWRIGHT) return
  const playwright = createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT)
  for (const engine of ['webkit','chromium']) await t.test(engine, async t => {
    const browser = await playwright[engine].launch()
    t.after(() => browser.close())
    const page = await browser.newPage({viewport:{width:390,height:812},hasTouch:true,isMobile:true})
    page.setDefaultTimeout(5000)
    const errors = []
    page.on('pageerror', e => errors.push(e.message))
    await page.addInitScript(() => {
      window.SparkHost = {
        snapshot: () => sessionStorage.files || '{}',
        hasNative: () => false,
        share: text => window.share = text,
        store(key,value) {
          sessionStorage.files = JSON.stringify({...JSON.parse(sessionStorage.files || '{}'),[key]:value})
          return true
        },
      }
    })
    async function open(slug) {
      await page.goto(pathToFileURL(join(dir,slug,'index.html')).href)
      await page.waitForFunction(() => window.__electrobunMobileReady)
    }
    await open('notes')
    await page.touchscreen.tap(88,170)
    await page.keyboard.insertText('Pocket')
    await page.touchscreen.tap(336,170)
    await page.waitForFunction(() => window.electrobunMobile.readTextFile('notes.txt') === 'Pocket')
    await page.reload()
    await page.waitForFunction(() => window.__electrobunMobileReady)
    await page.touchscreen.tap(188,320)
    // The first tap asks the worker to reveal Share in the next GPU UI frame.
    await page.waitForTimeout(300)
    await page.touchscreen.tap(54,224)
    await page.waitForFunction(() => window.share === 'Pocket')
    await open('kitchen-sink')
    await page.touchscreen.tap(85,249)
    await page.waitForFunction(() => window.electrobunMobile.readTextFile('example.txt') === 'Hello from Spark')
    await open('webview')
    await page.getByText('Herbal').tap()
    await page.getByText('5:00').waitFor()
    await page.getByText('Start brewing').tap()
    await page.getByText('4:59').waitFor()
    await page.getByText('Pause').tap()
    await page.getByText('Reset').tap()
    await page.getByText('5:00').waitFor()
    assert.deepEqual(errors, [])
  })
})

test('web export runs the precompiled guest without a native host', async t => {
  const dir = temporary(t)
  const kit = join(dir,'sdk')
  execFileSync(process.execPath, [join(import.meta.dirname,'stage.mjs'),kit])
  const app = resolve(import.meta.dirname,'../../../templates/spark-mobile')
  const out = join(dir,'site')
  execFileSync(process.execPath,[join(kit,'build.mjs'),'web',join(app,'main.ts'),
    join(app,'view.html'),out,'Spark','dev.test.spark','1.0.0'])
  const html = readFileSync(join(out,'index.html'),'utf8')
  assert.doesNotMatch(html,/window\.SparkHost|webkit\?\.messageHandlers|assemblyscript\/asc/)
  if (!process.env.MOBILE_PLAYWRIGHT) return
  const playwright = createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT)
  for (const engine of ['webkit','chromium']) await t.test(engine, async t => {
    const browser = await playwright[engine].launch()
    t.after(()=>browser.close())
    const page = await browser.newPage({viewport:{width:390,height:844}})
    const requests = []
    await page.route(/^https?:/,route=>{
      requests.push(route.request().url())
      return route.fulfill({contentType:'text/html',body:html})
    })
    page.setDefaultTimeout(6000)
    await page.goto('https://example.invalid/')
    const counter = page.getByRole('button',{name:'Sparks: 0'})
    await counter.waitFor()
    const box = await counter.boundingBox()
    await page.mouse.click(box.x+box.width/2,box.y+box.height/2)
    await page.getByRole('button',{name:'Sparks: 1'}).waitFor()
    assert.deepEqual(requests,['https://example.invalid/'])
  })
})

test('DOM web export binds native fields, text and classes to the Spark worker',async t=>{
  const dir=temporary(t)
  const kit=join(dir,'sdk')
  execFileSync(process.execPath,[join(import.meta.dirname,'stage.mjs'),kit])
  const app=resolve(import.meta.dirname,'../../../templates/spark-mobile-notes')
  const out=join(dir,'site')
  execFileSync(process.execPath,[join(kit,'build.mjs'),'web',join(app,'main.ts'),join(app,'view.html'),
    out,'Notes','dev.test.notes','1.0.0','{"renderer":"dom"}'])
  const html=readFileSync(join(out,'index.html'),'utf8')
  assert.doesNotMatch(html,/ui\.wasm|ui\.wgsl|Roboto-Subset|SparkHost/)
  if(!process.env.MOBILE_PLAYWRIGHT) return
  const playwright=createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT)
  for(const engine of ['chromium','webkit']) await t.test(engine,async t=>{
    const browser=await playwright[engine].launch()
    t.after(()=>browser.close())
    const page=await browser.newPage()
    page.setDefaultTimeout(5000)
    await page.route('https://example.invalid/',r=>r.fulfill({contentType:'text/html',body:html}))
    await page.goto('https://example.invalid/')
    const value='<img src=x> café 🐇'
    await page.locator('#draft').fill(value)
    await page.locator('.add').click()
    await page.getByText(value,{exact:true}).click()
    await page.waitForFunction(text=>document.querySelector("#draft").value===text,value)
    assert.equal(await page.locator('#draft').inputValue(),value)
    assert.equal(await page.locator('canvas,img').count(),0)
    await page.locator('.mode').click()
    await page.locator('main.night').waitFor()
  })
})
