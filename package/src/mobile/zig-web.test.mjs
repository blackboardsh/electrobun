import assert from 'node:assert/strict'
import {execFileSync} from 'node:child_process'
import {createRequire} from 'node:module'
import {mkdtempSync,readFileSync,rmSync,writeFileSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join,resolve} from 'node:path'
import test from 'node:test'

test('Zig web exports run identical app logic on DOM and GPU UI', {skip:!process.env.ZIG}, async t=>{
  const root=mkdtempSync(join(tmpdir(),'zig web '))
  t.after(()=>rmSync(root,{recursive:true,force:true}))
  const sdk=join(root,'sdk')
  execFileSync(process.execPath,[join(import.meta.dirname,'stage.mjs'),sdk])
  const entry=join(import.meta.dirname,'examples/zig-web/main.zig')
  const template=resolve(import.meta.dirname,'../../../templates/spark-mobile/view.html')
  function build(main,view,renderer){
    const out=join(root,renderer)
    execFileSync(process.execPath,[join(sdk,'build.mjs'),'web',main,view,out,'Zig','dev.test.zig','1.0.0',
      JSON.stringify({language:'zig',renderer})])
    return readFileSync(join(out,'index.html'),'utf8')
  }
  const dom=build(entry,template,'dom')
  const gpu=build(entry,template,'gpu')
  const wasm=html=>html.match(/"wasm":"([a-zA-Z0-9+/=]+)"/)[1]
  assert.ok(wasm(dom))
  assert.equal(wasm(dom),wasm(gpu))

  writeFileSync(join(root,'field.zig'),`
    const ui = @import("electrobun");
    export fn start() void { ui.setValue("field", "héllo 🐇") catch unreachable; }
    export fn save() void {
        var buf: [256]u8 = undefined;
        ui.text("result", ui.value("field", &buf)) catch unreachable;
        ui.setValue("field", "") catch unreachable;
    }
  `)
  writeFileSync(join(root,'view.html'),'<input id="field"><button onclick={save}>Save</button><output>{result}</output>')
  writeFileSync(join(root,'style.css'),'')
  const form=build(join(root,'field.zig'),join(root,'view.html'),'dom')

  if(!process.env.MOBILE_PLAYWRIGHT)return
  const pw=createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT)
  for(const engine of ['chromium','webkit']) await t.test(engine,async t=>{
    const browser=await pw[engine].launch()
    t.after(()=>browser.close())
    const page=await browser.newPage({viewport:{width:390,height:844}})
    page.setDefaultTimeout(5000)
    const pages={'/dom':dom,'/gpu':gpu,'/form':form}
    await page.route('https://example.invalid/**',r=>r.fulfill({contentType:'text/html',body:pages[new URL(r.request().url()).pathname]}))
    for(const renderer of ['dom','gpu']){
      await page.goto('https://example.invalid/'+renderer)
      const click=async name=>{
        const box=await page.getByRole('button',{name}).boundingBox()
        await page.mouse.click(box.x+box.width/2,box.y+box.height/2)
      }
      await click('Sparks: 0')
      await page.getByRole('button',{name:'Sparks: 1'}).waitFor()
      await click('Reset')
      await page.getByRole('button',{name:'Sparks: 0'}).waitFor()
      assert.equal(await page.locator('canvas').count()>0,renderer==='gpu')
    }
    await page.goto('https://example.invalid/form')
    assert.equal(await page.locator('#field').inputValue(),'héllo 🐇')
    const text='<em>hello 🐇</em>'
    await page.fill('#field',text)
    await page.click('button')
    await page.getByText(text,{exact:true}).waitFor()
    assert.equal(await page.locator('#field').inputValue(),'')
    assert.equal(await page.locator('em').count(),0)
  })
})
