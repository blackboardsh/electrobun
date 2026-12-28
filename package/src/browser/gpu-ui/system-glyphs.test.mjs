// Set SPARK_BROWSER_OUT and ELECTROBUN_TEST_PLAYWRIGHT to require both engines.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {existsSync, readFileSync} from 'node:fs'
import {createRequire} from 'node:module'
import {resolve} from 'node:path'
import {systemGlyphs} from './system-glyphs.js'

const require = createRequire(import.meta.url)
const {SPARK_BROWSER_OUT:kit,SPARK_ESBUILD} = process.env
const playwright = process.env.ELECTROBUN_TEST_PLAYWRIGHT || process.env.DASH_BROWSER_SMOKE_PLAYWRIGHT

test('glyph conversion uses current Wasm memory and keeps grayscale text tintable', t => {
  const memory = new WebAssembly.Memory({initial:1})
  const saved = globalThis.document
  t.after(()=>{if (saved === undefined) delete globalThis.document; else globalThis.document = saved})
  let color = false
  const context = {
    measureText:()=>({width:8,actualBoundingBoxLeft:2,actualBoundingBoxRight:9,actualBoundingBoxAscent:8,actualBoundingBoxDescent:2}),
    fillText(text){ assert.equal(text,'漢') },
    clearRect(){},
    getImageData(){ return {data:Uint8Array.from(color?[255,20,10,128]:[255,255,255,128])} },
  }
  globalThis.document = {createElement:()=>({getContext:()=>context})}
  const glyph = systemGlyphs(()=>memory.buffer)
  new Uint8Array(memory.buffer, 1, 3).set(new TextEncoder().encode('漢'))
  assert.equal(glyph(1,3,16,0,0,8,0),8)
  assert.deepEqual([...new Int32Array(memory.buffer,8,4)],[13,12,-3,9])
  memory.grow(1)
  assert.equal(glyph(1,3,16,0,0,8,32),1)
  assert.equal(new Uint8Array(memory.buffer)[32],128)
  color = true
  assert.equal(glyph(1,3,16,0,0,8,32),4)
  assert.deepEqual([...new Uint8Array(memory.buffer,32,4)],[5,10,128,128])
  context.getImageData=()=>{throw Error('readback unavailable')}
  assert.equal(glyph(1,3,16,0,0,8,32),0)
  assert.equal(glyph(1,3,16,0,0,8,0),0)
})

for (const name of ['webkit','chromium']) test(name+' platform glyphs in code and visual Markdown', {skip:!kit || !playwright}, async t=>{
  const engine = require(playwright)[name]
  if (!existsSync(engine.executablePath()) && !process.env.ELECTROBUN_TEST_PLAYWRIGHT) return t.skip('Browser missing')
  const script = require(SPARK_ESBUILD || 'esbuild').buildSync({
    entryPoints:[resolve(import.meta.dirname,'surface.js')],
    bundle:true,platform:'browser',format:'iife',globalName:'adapter',write:false,
  }).outputFiles[0].text
  const wasm = readFileSync(resolve(kit,'ui.wasm'),'base64')
  const font = readFileSync(resolve(kit,'Roboto-Subset.ttf'),'base64')
  const code = readFileSync(new URL('./components/JetBrainsMono-Regular.ttf',import.meta.url),'base64')
  const browser = await engine.launch({headless:true})
  try {
    const page = await browser.newPage({serviceWorkers:'block'})
    await page.route('**/*',r=>r.abort())
    await page.addScriptTag({content:script})
    const result = await page.evaluate(async ({wasm,font,code})=>{
      const bytes = src=>Uint8Array.from(atob(src),c=>c.charCodeAt(0))
      const module = await WebAssembly.compile(bytes(wasm))
      const painted=[], colors=[]
      const draw = CanvasRenderingContext2D.prototype.fillText
      CanvasRenderingContext2D.prototype.fillText = function(text,...args) {
        painted.push(text)
        return draw.call(this,text,...args)
      }
      const {ui,copy} = adapter.surface(module,bytes(font),()=>{},(kind,x,y,w,h,rgba)=>{
        if(kind===1)colors.push(rgba.some((v,i)=>i%4===3 && v>0))
      })
      ui.addFont(...copy('Code'),...copy(bytes(code)))
      const css = 'textarea{font:24px Code;line-height:34px;width:740px;height:85px;padding:0;margin:0;border:0;color:#84259f;background:white;white-space:pre}'
      if(!ui.mount(...copy(''),...copy(css)))throw Error('mount')
      const encode = text=>new TextEncoder().encode(text)
      const patch = records=>{
        const packet=[]
        const word = n=>packet.push(n&255,n>>8&255,n>>16&255,n>>>24)
        word(0x31505344);word(0);word(records.length)
        for(const row of records)for(const item of row){
          if(typeof item==='number'){word(item);continue}
          const b=encode(item);word(b.length)
          for(const v of b)packet.push(v)
        }
        const data=Uint8Array.from(packet)
        new DataView(data.buffer).setUint32(4,data.length,true)
        if(!ui.applyPatch(...copy(data)))throw Error('patch')
      }
      const create = (id,attr,value)=>[[1,id,'textarea'],[3,id,0,0],[6,id,'id','t'+id],[6,id,attr,value],[6,id,'value','Ascii only']]
      patch([...create(1,'data-code-editor',''),...create(2,'markdown','visual')])
      const frame = ()=>ui.frame(800,200,1)
      if(!frame())throw Error('frame')
      const initial = painted.length
      const cluster = '👩🏽‍💻'
      const sample = '🐇 '+cluster+' 🇨🇦 ❤️ 1️⃣ 漢 한 🌎'
      patch([[6,1,'value',sample+' ⚡ ⚡️'],[6,2,'value','**'+sample+'**']])
      const p=frame()
      const pixels=new Uint8Array(ui.memory.buffer,p,800*200*4).slice()
      const fromCpu = painted.slice()
      const gpu = ui.drawLayers(800,200,1,8192,8)
      const fromGpu = painted.slice(fromCpu.length)
      ui.suspendRenderer()
      const q=frame()
      const next=new Uint8Array(ui.memory.buffer,q,800*200*4)
      const same = pixels.every((v,k)=>next[k]===v)
      const id = ui.findView(...copy('#t1'))
      ui.focusNode(id)
      const begin=encode('🐇 ').length
      ui.setSelectionRange(id,begin,begin+encode(cluster).length)
      const [ptr,len] = new Uint32Array(ui.memory.buffer,ui.selectionBytes(),2)
      const copied = new TextDecoder().decode(new Uint8Array(ui.memory.buffer,ptr,len))
      // More distinct characters than fit in the measurement cache. Avoid
      // rasterizing those thousands of glyphs outside the retained field.
      const longLine = Array.from({length:5000},(_,i)=>String.fromCodePoint(0x4e00+i)).join('')
      painted.length=0
      patch([[6,1,'value',longLine]])
      if(!frame() || !ui.drawLayers(800,200,1,8192,8))throw Error('long line')
      const longDraws=painted.length
      const before=ui.memory.buffer.byteLength
      for(let i=0;i<8;i++) {
        ui.suspendRenderer()
        if(!frame())throw Error('resume')
      }
      return {initial,fromCpu,fromGpu,same,copied,gpu,colors,longDraws,growth:ui.memory.buffer.byteLength-before}
    },{wasm,font,code})
    assert.equal(result.initial,0)
    assert.equal(result.copied,'👩🏽‍💻')
    assert.ok(result.gpu>0)
    assert.ok(result.same)
    for(const calls of [result.fromCpu,result.fromGpu]){
      for(const glyph of ['🐇','👩🏽‍💻','🇨🇦','❤️','1️⃣','漢','한','🌎','⚡️'])assert.ok(calls.includes(glyph),glyph)
      assert.ok(!calls.includes('⚡'),'keep the supplied monochrome glyph')
      assert.ok(!calls.includes('👩'),'shape a joined emoji as one glyph')
    }
    if(process.platform==='darwin') assert.ok(result.colors.some(Boolean),'color atlas contains emoji')
    assert.ok(result.longDraws < 1000,'offscreen raster calls '+result.longDraws)
    assert.ok(result.growth < 1024*1024,'resuming grew by '+result.growth)
  } finally {
    await browser.close()
  }
})
