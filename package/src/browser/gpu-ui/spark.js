import {createHostOverlays} from './overlays.js'
// Trusted local Spark components. The host owns both Wasm instances, and
// only transfers bounded value copies across the guest/renderer boundary.
import {keyboardModifiers,mountUI} from './components/surface.js'
import {editorFormatShortcut} from './components/ime.js'
import {createIntlImports} from './intl.js'

export async function mountSpark(host,{instantiate,guest,runtime,css,init,effect,fonts,afterPaint,error=console.error,shortcut,textInput,dragText,signal}) {
  signal?.throwIfAborted()
  let app, surface, stopped=false, queued=false, painting=false
  const decoder=new TextDecoder(), encoder=new TextEncoder()
  const timers=new Set()
  app=await instantiate(guest,{hop:createIntlImports(()=>app.memory.buffer)})
  signal?.throwIfAborted()
  function copy(bytes){
    if(typeof bytes==='string')bytes=encoder.encode(bytes)
    const ui=surface.ui
    const p=ui.alloc(Math.max(1,bytes.length))
    if (!p) throw Error('Cannot allocate GPU UI message')
    new Uint8Array(ui.memory.buffer,p,bytes.length).set(bytes)
    return [p,bytes.length]
  }
  function schedule(){
    if(stopped||queued)return
    queued=true
    queueMicrotask(()=>{
      queued=false
      if(!stopped)try{frame()}catch(e){stopped=true;error(e)}
    })
  }
  function dispatch(id,ui){
    const ptr=ui.patchEvent()
    if(!ptr||stopped)return
    const buf=ui.memory.buffer
    const [v,n,k,m,mods,x,y,button,target]=new Int32Array(buf,ptr,12)
    const text=(p,l)=>decoder.decode(new Uint8Array(buf,p,l))
    const flags=app.input(id,ui.isPassword(target)?'':text(v,n),text(k,m),mods,x,y,button)
    ui.patchResult(flags)
    schedule()
  }
  function find(id){
    return surface.ui.findViewById(...copy(id))
  }
  // Available to trusted platform adapters for explicit credential submissions.
  // Private values never travel through the guest, event payload or patch queue.
  function takePrivate(id){
    if(stopped || typeof id!=='string' || !id)return ''
    const ui=surface.ui,node=find(id)
    if(!node || !(ui.textInputFlags?.(node)&2))return ''
    const p=ui.fieldInfo(node)
    if(!p)return ''
    const [ptr,len]=new Uint32Array(ui.memory.buffer,p,2)
    const bytes=new Uint8Array(ui.memory.buffer,ptr,len)
    const value=decoder.decode(bytes)
    bytes.fill(0)
    if(!ui.loadField(node,...copy('')))throw Error('Unable to clear private control')
    surface.invalidate()
    return value
  }
  function bounds(id){
    const ui=surface.ui, node=find(id)
    const ptr=node && ui.viewBounds(node)
    return ptr?Array.from(new Float32Array(ui.memory.buffer,ptr,4)):null
  }
  function send(action,arg='',value=''){
    if(stopped)return
    app.globalEvent(action,arg,0,value)
    schedule()
  }
  function flush(){
    for(let r;(r=app.nextEffect())!=null;){
      const name=app.effectName(r), arg=app.effectArg(r), value=app.effectValue(r)
      const valid=()=>!stopped && app.acceptsReply(r)
      const reply=(action,a='',v='')=>{
        if(valid()&&app.reply(r,action,a,v))schedule()
      }
      if(name==='dragData' && typeof dragText==='function'){
        if(valid() && dragText(app,r))surface.provideDragText(arg,value)
      }else if(name==='timer'){
        const timer=setTimeout(()=>{timers.delete(timer);reply(arg)},Math.max(0,Number(value)))
        timers.add(timer)
      }else if(name==='focus'||name==='scrollIntoView'||name==='select'){
        const node=find(arg)
        if(node){
          if(name==='scrollIntoView')surface.ui.patchScrollIntoView(node)
          else{
            surface.requestFocus(node)
            if(name==='select')surface.ui.editKey(...copy('a'),false,true,false,false,false)
          }
          surface.invalidate()
        }
      }else effect?.({app,request:r,name,arg,value,reply,valid,bounds,schedule,surface,takePrivate})
    }
  }
  let theme='',accent=''
  function frame(){
    if(painting)throw Error('Cannot reenter GPU UI frame')
    painting=true
    try{
      const ui=surface.ui
      app.frame()
      const len=app.packetLength(),ptr=app.packetPointer()
      if(len<12||len>16777216)throw Error('Spark update exceeds document limits')
      if(len>12&&!ui.applyPatch(...copy(new Uint8Array(app.memory.buffer,ptr,len))))throw Error('GPU UI rejected update')
      const nextTheme=app.documentTheme?.()||'dark',nextAccent=app.documentAccent?.()||'carrot'
      if(theme!==nextTheme||accent!==nextAccent){
        if(!ui.patchDocumentTheme(...copy(nextTheme),...copy(nextAccent)))throw Error('Invalid Spark document theme')
        theme=nextTheme;accent=nextAccent
      }
      surface.invalidate()
      flush()
    }finally{painting=false}
  }
  // A host-only input writes directly to a native adapter (e.g. PTY).
  // Guest state changes still schedule via replies and explicit invalidation.
  // Existing truthy handlers retain their normal guest frame.
  function handled(result){
    if(!result)return false
    if(result!=='host-only')schedule()
    return true
  }
  function key(e){
    const ui=surface.ui, id=ui.focusedNode()
    const secret=id && (ui.textInputFlags ? ui.textInputFlags(id)&2 : ui.isPassword(id))
    const cancelDrag=e.key==='Escape' && ui.hasInternalDrag?.()
    if(!secret && !cancelDrag && handled(shortcut?.(app,e)))return true
    const down=e.type==='keydown'
    const keyName=e.key!=='f' && editorFormatShortcut(ui,id,e)?'f':e.key
    const flags=surface.ui.patchKey(...copy(keyName),keyboardModifiers(e),down)
    if(flags&2)e.stopPropagation()
    if(flags&1)e.preventDefault()
    surface.invalidate()
    if(!down || (flags&1))return !!(flags&1)
    if(e.metaKey||e.ctrlKey)return !['v','c','x'].includes(e.key.toLowerCase())
    return [...e.key].length!==1 || !surface.ui.fieldInfo(surface.ui.focusedNode())
  }
  let blink
  const motion=matchMedia('(prefers-reduced-motion: reduce)')
  function painted(renderer){
    const ui=surface.ui
    const p=app.geometry && ui.patchObserve?.()
    if(p){
      const count=new Uint32Array(ui.memory.buffer,p,1)[0]
      const items=new Int32Array(ui.memory.buffer,p+4,count*11).slice()
      for(let i=0;i<items.length;i+=11)app.geometry(...items.subarray(i+1,i+11))
      schedule()
    }
    clearTimeout(blink)
    const delay=ui.nextFrameDelay()
    if(delay===0)surface.invalidate()
    else if(delay>0)blink=setTimeout(surface.invalidate,delay)
    try{afterPaint?.(renderer,overlays)}finally{overlays.finish()}
  }
  surface=mountUI(host,runtime,{html:'',css,fonts,dispatch,key,keyup:key,textDrag:typeof dragText==='function'?flush:undefined,
    textInput:textInput && (text=>!stopped && handled(textInput(app,text))),
    beforePaint:()=>surface.ui.setFrameTime(performance.now()/1000,motion.matches),afterPaint:painted,error})
  const overlays=createHostOverlays(host,surface.ui,find)
  const observer=new ResizeObserver(()=>{
    const {clientWidth:w,clientHeight:h}=surface.root
    app.put(app.workspace(),'viewportWidth',String(w))
    app.put(app.workspace(),'viewportHeight',String(h))
    send('viewport','',String(h))
  })
  try{
    // A reduced-motion frame may have no scheduled successor. Wake only the
    // renderer, which samples the current preference just before painting.
    motion.addEventListener?.('change',surface.invalidate)
    init?.(app,app.workspace(),schedule)
    observer.observe(surface.root)
    frame()
  }catch(e){dispose();throw e}
  function dispose(){
    stopped=true
    motion.removeEventListener?.('change',surface.invalidate)
    clearTimeout(blink)
    observer.disconnect()
    for(const timer of timers)clearTimeout(timer)
    overlays.dispose()
    surface.dispose()
  }
  return {app,surface,schedule,send,bounds,dispose}
}
export {loadUI} from './components/surface.js'
