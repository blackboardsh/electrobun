// Run after ui-core/build-browser.sh. Uses one real engine for both documents.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { build } from 'esbuild'
const engines = createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT || 'playwright')
const script = (await build({ entryPoints:[new URL('../gpu-ui/components/surface.js',import.meta.url).pathname],
  bundle:true, format:'iife',globalName:'UI',write:false,define:{'import.meta.url':'self.location.href'} })).outputFiles[0].text
const kit = name => readFileSync(new URL('../../ui-core/zig-out/browser/'+name,import.meta.url)).toString('base64')
const actualFocus=[]
for (const engine of ['chromium','webkit']) {
  const browser = await engines[engine].launch()
  try {
    const page = await browser.newPage()
    page.on('pageerror',e=>console.log(engine,'PAGE ERROR',String(e)))
    page.on('console',m=>console.log(engine,m.type(),m.text()))
    page.setDefaultTimeout(4500)
    await page.setContent('<main style="position:relative;display:flex;width:600px;height:200px"><div style="width:50%"></div><div style="width:50%"></div></main>')
    await page.addScriptTag({content:script})
    await page.evaluate(async ([binary,font])=>{
      const bytes = b => Uint8Array.from(atob(b), c=>c.charCodeAt(0))
      const kit = {module:await WebAssembly.compile(bytes(binary)),font:bytes(font)}
      const host = document.querySelector('main')
      const windowRenderer = UI.createWindowRenderer(host,kit)
      const calls = window.calls = []
      const paint = window.paint = [0,0]
      const open = i => UI.mountUI(host.querySelectorAll(':scope>div')[i],kit,{
        label:'region '+i,windowRenderer,values:{name:'Edit '+i},
        html:'<button onclick={act}>{name}</button><textarea id="field" aria-label="Text"></textarea>',
        css:'body{background:#111;color:white;--paper:#123}body.light{--paper:#fed}textarea{width:200px;height:100px;background:var(--paper)}',
        actions:{act:()=>calls.push(i)},afterPaint:()=>paint[i]++,
      })
      let left = open(0)
      const right = open(1)
      window.markdownTest = async source => {
        const panel=document.createElement('div')
        panel.style.cssText='position:absolute;inset:0;width:520px;height:120px'
        host.append(panel)
        let inputs=0
        const view=UI.mountUI(panel,kit,{windowRenderer,layer:1,
          html:'<textarea id="md" markdown="visual" oninput={changed}></textarea>',
          css:'body{margin:0}textarea{display:block;margin:0;padding:0;border:0;border-radius:0;width:520px;height:120px;font-size:16px;line-height:24px;color:black;background:white;white-space:pre-wrap}',
          actions:{changed:()=>inputs++}})
        const frame=()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
        const ctx=host.querySelector('canvas').getContext('2d')
        function inkEnd(top) {
          const pixels=ctx.getImageData(0,top,500,24).data
          let right=-1
          for(let i=0;i<pixels.length;i+=4)if(pixels[i]<220)right=Math.max(right,i/4%500)
          return right
        }
        async function measure(mode) {
          if(mode!==undefined)view.markdownMode('#md',mode)
          await frame()
          if(view.field('#md')!==source||inputs)throw Error('Mode change edited the source')
          return [inkEnd(0),inkEnd(48),view.markdownLinkAt('#md',12,12),view.markdownLinkAt('#md',90,12)]
        }
        view.load('#md',source)
        const visual=await measure(),styled=await measure(true),raw=await measure(false)
        const restored=await measure('visual')
        const {x,y}=view.root.getBoundingClientRect()
        window.taskResult=async()=>{
          await frame()
          const result=[view.field('#md'),inputs]
          view.markdownMode('#md',false)
          await frame()
          result.push(view.field('#md'))
          view.dispose()
          panel.remove()
          return result
        }
        return {visual,styled,raw,restored,x,y}
      }
      window.suggestionTest = async () => {
        const panel = document.createElement('div')
        panel.style.cssText='position:absolute;inset:0;width:280px;height:110px'
        host.append(panel)
        let inputs=0, paints=0
        const editor=UI.mountUI(panel,kit,{windowRenderer,layer:1,
          html:'<textarea id="code" data-code-editor oninput={changed}></textarea>',
          css:'textarea{width:270px;height:100px;color:white;background:#111}',
          actions:{changed:()=>inputs++},afterPaint:()=>paints++})
        const frame=()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
        const id=editor.node('#code'),ui=editor.ui,source='🐇.ho'
        const caret=new TextEncoder().encode(source).length
        editor.load('#code',source)
        editor.focus('#code')
        if(!editor.applyEditorCompletion('#code',source,source,caret))throw Error('Missing editor caret')
        await frame()
        const start=paints
        if(ui.setEditorSuggestion(id,source,source.length,'bad'))throw Error('Accepted a UTF-16 cursor')
        if(!ui.setEditorSuggestion(id,source,caret,'p()'))throw Error('Missing suggestion')
        if(ui.setEditorSuggestion(id,'outdated',caret,'bad'))throw Error('Accepted a stale document')
        await frame()
        if(paints===start||inputs||editor.field('#code')!==source)throw Error('Preview must paint without editing')
        if(right.ui.hasEditorSuggestion(right.node('#field'))||!ui.hasEditorSuggestion(id))throw Error('Wrong document')
        ui.clearEditorSuggestion(id)
        if(ui.acceptEditorSuggestion(id))throw Error('Accepted a cleared suggestion')
        if(!ui.setEditorSuggestion(id,source,caret,'p()')||!ui.acceptEditorSuggestion(id))throw Error('Failed to accept')
        await frame()
        if(inputs!==1||ui.hasEditorSuggestion(id)||ui.acceptEditorSuggestion(id))throw Error('Duplicate input')
        const after=editor.field('#code')
        editor.root.dispatchEvent(new KeyboardEvent('keydown',{key:'z',ctrlKey:true}))
        await frame()
        const undone=editor.field('#code')
        editor.dispose()
        panel.remove()
        if(ui.setEditorSuggestion(id,source,caret,'late'))throw Error('Updated a disposed view')
        return [after,undone,right.field('#field')]
      }
      window.openStrip = () => {
        left.dispose()
        right.dispose()
        const select = name => {
          calls.push(name)
          strip.set('later', +(name === 'Later'))
        }
        const strip = UI.mountUI(host.querySelector('div'),kit,{
          windowRenderer, values:{later:0},
          afterPaint(){window.traceFocus?.('paint')},
          html:`<button onclick={add}>New script</button>
            <div role="tablist" aria-label="Sections">
              <button id="first" role="tab" aria-selected={!later} onclick={first}>First</button>
              <button id="skip" role="tab" disabled>Skip</button>
              <button id="later" role="tab" aria-selected={!!later} onclick={laterTab}>Later</button>
            </div>`,
          css:'button{width:80px;height:30px}div{display:flex}',
          tabPanels:Object.fromEntries(['first','skip','later'].map(id=>['#'+id,{id:id+'-tab',controls:id+'-panel'}])),
          actions:{add:()=>calls.push('add'),first:()=>select('First'),laterTab:()=>select('Later')},
        })
        const panel = document.createElement('div')
        panel.id = 'first-panel'
        panel.setAttribute('role','tabpanel')
        panel.setAttribute('aria-labelledby','first-tab')
        panel.tabIndex = 0
        host.append(panel)
        const name=e=>e===strip.root?'root':e?.id||e?.tagName||'-'
        const log=window.focusLog=[]
        const trace=window.traceFocus=(label,event)=>log.push([label,name(event?.target),name(event?.relatedTarget),
          name(document.activeElement),strip.ui.focusedNode(),strip.root.getAttribute('aria-activedescendant'),
          document.getElementById('first-tab')?.getAttribute('aria-selected'),event?.defaultPrevented])
        for (const type of ['pointerdown','pointerup','mousedown','mouseup','click','focus','blur','focusin','focusout','keydown','keyup','lostpointercapture']) {
          document.addEventListener(type,e=>trace(type+':capture',e),true)
          document.addEventListener(type,e=>trace(type+':bubble',e))
        }
        trace('mounted first='+strip.node('#first')+' later='+strip.node('#later'))
        calls.length = 0
      }
      window.changeTheme = async () => {
        const ctx = host.querySelector('canvas').getContext('2d')
        const pixel = x => Array.from(ctx.getImageData(x,60,1,1).data).slice(0,3)
        const frame = () => new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
        const leftCount = paint[0]
        right.bodyClass('light')
        await frame()
        const colors = [pixel(100),pixel(400)]
        const n = paint[1]
        right.bodyClass('light')
        await frame()
        if (leftCount !== paint[0] || paint[1] !== n) throw Error('Redundant paint after a palette change')
        right.bodyClass('')
        await frame()
        return [...colors,pixel(400),right.field('#field')]
      }
      window.imageTest = async () => {
        const element = document.createElement('div')
        element.style.cssText='position:absolute;top:0;left:0;width:80px;height:80px'
        host.append(element)
        const view=UI.mountUI(element,kit,{windowRenderer,layer:1,
          html:'<img src="preview">',css:'body{margin:0;background:#000}img{display:block;width:80px;height:80px}'})
        const ctx=host.querySelector('canvas').getContext('2d')
        const pixel=async()=>{
          await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
          return Array.from(ctx.getImageData(30,30,1,1).data)
        }
        const colors=[await pixel()]
        view.setImage('preview',1,1,new Uint8ClampedArray([255,0,0,128]))
        colors.push(await pixel())
        view.setImage('preview',1,1,new Uint8Array([0,255,0,255]))
        colors.push(await pixel())
        view.removeImage('preview')
        colors.push(await pixel())
        view.dispose()
        element.remove()
        return colors
      }
      window.scrollTest = async () => {
        const scroll = document.createElement('div')
        scroll.style.cssText='position:absolute;top:20px;left:40px;width:100px;height:70px;overflow:auto'
        const panel = document.createElement('div')
        // Layout extends over the right pane, but the scrollport does not.
        panel.style.cssText='width:400px;height:300px'
        let overlayPaints=0
        host.append(scroll)
        scroll.append(panel)
        const view = UI.mountUI(panel,kit,{windowRenderer,layer:1,clipTo:[scroll],afterPaint:()=>overlayPaints++,
          html:'<div></div>',css:'body{background:#f00}div{height:100px;background:#0f0}'})
        const ctx = host.querySelector('canvas').getContext('2d')
        const pixel = y => Array.from(ctx.getImageData(65,y,1,1).data).slice(0,3)
        const frame=()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
        await frame()
        await frame() // Let the initial ResizeObserver callbacks settle.
        const initial=overlayPaints
        right.set('name','Right updated')
        await frame()
        if(overlayPaints!==initial)throw Error('Clipped overlay repainted for a disjoint change')
        window.edit()
        await frame()
        if(overlayPaints<=initial)throw Error('Overlapping dirty panel must restore its overlay')
        const before=pixel(50)
        scroll.scrollTop=120
        await frame()
        const colors=[before,pixel(50),pixel(95)]
        view.dispose()
        scroll.remove()
        await frame()
        return [...colors,pixel(50)]
      }
      if(left.ui.memory!==right.ui.memory)throw Error('Expected one UI heap')
      right.load('#field','right hand draft')
      window.edit = () => left.set('name','Updated')
      window.recycle = () => {
        left.dispose()
        let size
        for(let i=0;i<100;i++){
          const view = open(0)
          view.load('#field','ephemeral')
          view.dispose()
          if(i===10)size=right.bytes
        }
        if(right.bytes>size+65536)throw Error('Document churn grew the heap')
        left = open(0)
        return right.field('#field')
      }
    },[kit('ui.wasm'),kit('Roboto-Subset.ttf')])
    await page.getByRole('button',{name:'Edit 1'}).waitFor()
    assert.equal(await page.locator('canvas').count(),1)
    await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))))
    assert.deepEqual(await page.evaluate(()=>window.changeTheme()),[[17,34,51],[255,238,221],[17,34,51],'right hand draft'])
    const count = await page.evaluate(()=>{window.edit();return window.paint[1]})
    await page.getByRole('button',{name:'Updated'}).waitFor()
    assert.equal(await page.evaluate(()=>window.paint[1]),count)
    assert.equal(await page.evaluate(()=>window.recycle()),'right hand draft')
    for(const name of ['Edit 0','Edit 1'])await page.getByRole('button',{name}).dispatchEvent('click')
    assert.deepEqual(await page.evaluate(()=>window.calls),[0,1])
    const [before,after,outside,removed]=await page.evaluate(()=>window.scrollTest())
    assert.deepEqual(before,[0,255,0])
    assert.deepEqual(after,[255,0,0])
    assert.notDeepEqual(outside,after)
    assert.notDeepEqual(removed,after)
    assert.deepEqual(await page.evaluate(()=>window.imageTest()),[
      [0,0,0,255],[128,0,0,255],[0,255,0,255],[0,0,0,255]])
    assert.deepEqual(await page.evaluate(()=>window.suggestionTest()),['🐇.hop()','🐇.ho','right hand draft'])
    const source='[Dash](https://dash.test/guide)\n- [ ] Check\n**Bold**'
    const {visual,styled,raw,restored,x,y}=await page.evaluate(text=>window.markdownTest(text),source)
    assert.deepEqual(restored,visual)
    // Check actual painted line widths: no link target or bold delimiters.
    assert.ok(visual[0]>20 && visual[0]<48 && styled[0]>150 && raw[0]>150)
    assert.ok(visual[1]>20 && visual[1]+14<styled[1] && visual[1]+14<raw[1])
    for(const line of [visual,styled])assert.deepEqual(line.slice(2),['https://dash.test/guide',null])
    assert.deepEqual(raw.slice(2),[null,null])
    await page.mouse.click(x+4,y+36)
    const checked=source.replace('[ ]','[x]')
    assert.deepEqual(await page.evaluate(()=>window.taskResult()),[checked,1,checked])
    await page.evaluate(()=>window.openStrip())
    const list = page.getByRole('tablist',{name:'Sections'})
    await list.waitFor()
    const first = list.getByRole('tab',{name:'First'})
    const later = list.getByRole('tab',{name:'Later'})
    assert.equal(await first.getAttribute('aria-controls'),'first-panel')
    assert.equal(await page.getByRole('tabpanel',{name:'First'}).count(),1)
    assert.equal(await first.getAttribute('tabindex'),'0')
    assert.equal(await later.getAttribute('tabindex'),'-1')
    const focused = () => page.evaluate(()=>document.activeElement.id)
    await page.getByRole('button',{name:'New script'}).focus()
    await page.keyboard.press('Space')
    await page.keyboard.press('Tab')
    assert.equal(await focused(),'first-tab')
    await page.keyboard.press('ArrowRight')
    assert.equal(await focused(),'later-tab')
    await list.getByRole('tab',{name:'Later',selected:true}).waitFor()
    assert.equal(await later.getAttribute('tabindex'),'0')
    assert.equal(await first.getAttribute('tabindex'),'-1')
    await page.keyboard.press('ArrowRight')
    assert.equal(await focused(),'first-tab')
    await page.keyboard.press('ArrowLeft')
    await page.keyboard.press('Home')
    await page.keyboard.press('End')
    await page.keyboard.press('Enter')
    await page.keyboard.press('Tab')
    assert.equal(await focused(),'first-panel')
    await page.keyboard.press('Shift+Tab')
    assert.equal(await focused(),'later-tab')
    await page.evaluate(()=>window.traceFocus('click-next'))
    const box = await first.boundingBox()
    assert.equal(await first.evaluate(el=>getComputedStyle(el).pointerEvents),'none')
    await page.mouse.click(box.x+box.width/2,box.y+box.height/2)
    await list.getByRole('tab',{name:'First',selected:true}).waitFor()
    actualFocus.push(await focused())
    const trace=await page.evaluate(async()=>{
      window.traceFocus('selected')
      await new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r)))
      window.traceFocus('settled')
      return window.focusLog
    })
    console.log(engine,'EVENT TARGET RELATED ACTIVE WASM ARIA-ACTIVE SELECTED PREVENTED')
    for (const row of trace) console.log(engine,JSON.stringify(row))
    assert.deepEqual(await page.evaluate(()=>window.calls),['add','Later','First','Later','First','Later','Later','First'])
    console.log(engine,'shared UI heap, isolated fields, actions, disposal and independent region paints passed')
  } finally {await browser.close()}
}
assert.deepEqual(actualFocus,['first-tab','first-tab'])
