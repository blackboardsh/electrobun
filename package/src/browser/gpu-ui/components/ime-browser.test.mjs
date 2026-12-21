// Opt-in native event test. Use SPARK_BROWSER_OUT with ui.wasm and
// ELECTROBUN_TEST_PLAYWRIGHT pointing at the Playwright package.
// No service, persistent browser profile or system clipboard is used.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createRequire} from 'node:module'
import {existsSync,readFileSync} from 'node:fs'
import {resolve} from 'node:path'

const {SPARK_BROWSER_OUT:kit,SPARK_ESBUILD}=process.env
const playwright=process.env.ELECTROBUN_TEST_PLAYWRIGHT || process.env.DASH_BROWSER_SMOKE_PLAYWRIGHT
const require=createRequire(import.meta.url)
for(const name of ['webkit','chromium'])test(name+' native Spark input, undo, clipboard, text drops and focus', {skip:!kit||!playwright}, async t=>{
  const engine=require(playwright)[name]
  if(!existsSync(engine.executablePath()) && !process.env.ELECTROBUN_TEST_PLAYWRIGHT)return t.skip('Browser not installed')
  const {buildSync}=require(SPARK_ESBUILD||'esbuild')
  const bundle=buildSync({
    entryPoints:[resolve(import.meta.dirname,'ime-fixture.mjs')],write:false,bundle:true,
    platform:'browser',target:'es2022',format:'iife',globalName:'fixture',
  }).outputFiles[0].text
  const wasm=readFileSync(resolve(kit,'ui.wasm'),'base64')
  const font=readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url),'base64')
  const browser=await engine.launch({headless:true})
  try{
    const page=await browser.newPage({viewport:{width:720,height:640},serviceWorkers:'block'})
    const errors=[]
    page.on('pageerror',e=>errors.push(e))
    await page.route('**/*',route=>route.abort())
    await page.setContent('<style>body{margin:0}main{position:absolute;left:12px;top:8px;width:540px;height:530px}</style><main></main><input id="other"><iframe id="sibling" srcdoc="<input>"></iframe>')
    await page.addScriptTag({content:bundle})
    await page.evaluate(async({wasm,font})=>{
      const decode=s=>Uint8Array.from(atob(s),ch=>ch.charCodeAt(0))
      const runtime={module:await WebAssembly.compile(decode(wasm)),font:decode(font)}
      const fields=[
        ['code','textarea',{'data-code-editor':'',value:'abc'}],['txt','textarea',{}],['one','input',{}],
        ['pass','input',{type:'password'}],['token','textarea',{'data-private':''}],
        ['ro','textarea',{readonly:'',value:'read'}],['term','textarea',{readonly:'','data-gpu-terminal':'true'}],
        ['off','input',{disabled:''}],['md','textarea',{markdown:'visual'}],
      ]
      const css='body{margin:0}input,textarea{display:block;width:340px;height:34px;font:14px/20px monospace;padding:2px;border:0;margin:0}textarea{height:60px}'
      const {spark,requestFocus,inputs}=await fixture.imeFixture(document.querySelector('main'),runtime,fields,css)
      const {surface}=spark,{ui,root}=surface
      const id=k=>surface.node('#'+k)
      window.formatCount=()=>inputs.filter(event=>event.key==='f' && (event.mods&15)===5).length
      const paint=()=>new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(done)))
      Object.assign(window,{surface,requestFocus,paint,ui,field:k=>surface.field('#'+k),focusField:k=>surface.focus('#'+k)})
      window.range=k=>Array.from(new Uint32Array(ui.memory.buffer,ui.fieldInfo(id(k)),5)).slice(2)
      window.select=(k,a,c)=>{
        if(!ui.setSelectionRange(id(k),a,c))throw Error('Invalid selection')
        surface.invalidate()
      }
      window.clip=(type,data='')=>{
        const e=new Event(type,{bubbles:true,cancelable:true})
        const transfer=new DataTransfer()
        if(data)transfer.setData('text/plain',data)
        Object.defineProperty(e,'clipboardData',{value:transfer})
        document.activeElement.dispatchEvent(e)
        return [e.defaultPrevented,transfer.getData('text/plain')]
      }
      window.drop=(k,text,file=false)=>{
        const [x,y]=surface.bounds('#'+k),r=root.getBoundingClientRect()
        const transfer=new DataTransfer()
        transfer.setData('text/plain',text)
        if(file)transfer.items.add(new File(['local fixture'],'fixture.txt'))
        return ['dragover','drop'].map(type=>{
          const e=new MouseEvent(type,{bubbles:true,cancelable:true,clientX:r.left+x+3,clientY:r.top+y+9})
          Object.defineProperty(e,'dataTransfer',{value:transfer})
          root.querySelector('canvas:not([hidden])').dispatchEvent(e)
          return e.defaultPrevented
        })
      }
      await paint()
    },{wasm,font})
    const read=k=>page.evaluate(key=>field(key),k)
    const undo=()=>page.keyboard.press('ControlOrMeta+z')
    assert.equal(await page.evaluate(async()=>{requestFocus('code');await paint();return document.activeElement.tagName}),'TEXTAREA')
    await page.keyboard.press('Shift+Alt+f')
    assert.ok(await page.evaluate(()=>formatCount()>0))
    assert.equal(await read('code'),'abc')
    await page.evaluate(()=>select('code',3,0))
    await page.keyboard.insertText('alpha\nbeta\r\ngamma\rdelta 🐇')
    assert.equal(await read('code'),'alpha\nbeta\ngamma\ndelta 🐇')
    const {scroll,delta}=await page.evaluate(async()=>{
      await paint()
      const r=surface.root.getBoundingClientRect(),b=document.activeElement.getBoundingClientRect()
      const [x,y]=new Float32Array(ui.memory.buffer,ui.imeRect(),4)
      return {scroll:range('code')[2],delta:Math.hypot(b.x-r.x-x,b.y-r.y-y)}
    })
    assert.ok(scroll>0 && delta<0.1)
    await undo()
    assert.equal(await read('code'),'abc')
    assert.deepEqual(await page.evaluate(()=>range('code').slice(0,2)),[3,0])
    // Operating system candidate windows are unavailable headlessly. Use
    // the native textarea's composition events around real keyboard input.
    await page.keyboard.type('a')
    await page.evaluate(()=>{
      const target=document.activeElement
      for(const [type,data] of [['compositionstart',''],['compositionupdate','yuki'],['compositionend','雪']])
        target.dispatchEvent(new CompositionEvent(type,{bubbles:true,data}))
    })
    await page.keyboard.type('b')
    assert.equal(await read('code'),'a雪b')
    for(const expected of ['a雪','a','abc']){
      await undo()
      assert.equal(await read('code'),expected)
    }
    assert.deepEqual(await page.evaluate(()=>range('code').slice(0,2)),[3,0])
    // Same keyboard sequence and undo boundaries as the standalone editor.
    await page.keyboard.type('ab')
    await page.keyboard.press('Enter')
    await page.keyboard.type('cd')
    for(let i=0;i<4;i++)await page.keyboard.press('Backspace')
    assert.equal(await read('code'),'a')
    for(const expected of ['ab\n','ab\ncd','ab','abc']){
      await undo()
      assert.equal(await read('code'),expected)
    }
    await page.keyboard.insertText('x')
    await page.keyboard.insertText('\n')
    await page.keyboard.type('end')
    assert.equal(await read('code'),'x\nend')
    await page.evaluate(()=>select('code',1,5))
    assert.deepEqual(await page.evaluate(()=>clip('copy')),[true,'\nend'])
    // Cmd+V and Ctrl+V must be left available to the native paste event.
    for(const meta of [true,false]){
      assert.ok(await page.evaluate(metaKey=>document.activeElement.dispatchEvent(new KeyboardEvent('keydown',
        {bubbles:true,cancelable:true,key:'v',ctrlKey:!metaKey,metaKey})),meta))
    }
    assert.ok(await page.evaluate(()=>clip('paste','9\r\n8\r7')[0]))
    assert.equal(await read('code'),'x9\n8\n7')
    await undo()
    assert.equal(await read('code'),'x\nend')
    for(const key of ['txt','md','one','pass','token','ro','off','term']){
      const allowed=['txt','md','one'].includes(key)
      assert.deepEqual(await page.evaluate(async k=>{await paint();return drop(k,'HI\nX')},key),[allowed,allowed])
      assert.equal(await read(key),allowed?(key==='one'?'HIX':'HI\nX'):(key==='ro'?'read':''))
    }
    assert.deepEqual(await page.evaluate(()=>drop('txt','ignore',true)),[false,false])
    for(const key of ['pass','token']){
      assert.equal(await page.evaluate(k=>{focusField(k);return document.activeElement.type},key),'password')
      await page.keyboard.insertText('secret')
      assert.equal(await read(key),'secret')
      await page.evaluate(k=>select(k,0,6),key)
      assert.deepEqual(await page.evaluate(()=>clip('cut')),[true,''])
      assert.equal(await read(key),'secret')
    }
    assert.equal(await page.evaluate(async()=>{
      document.querySelector('#other').focus()
      requestFocus('code')
      await paint()
      return document.activeElement.id
    }),'other')
    assert.equal(await page.evaluate(async()=>{
      document.querySelector('iframe').contentDocument.querySelector('input').focus()
      requestFocus('code')
      await paint()
      return document.activeElement.id
    }),'sibling')
    assert.deepEqual(errors,[])
  }finally{await browser.close()}
})
