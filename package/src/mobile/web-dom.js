// Single trusted app, one precompiled Spark worker. No native or GPU UI bridge.
// Markup and CSS are build inputs. Values from the worker are always data.
async function bootDOM({wasm,files,assets}) {
  const bytes = value => Uint8Array.from(atob(value), c=>c.charCodeAt(0))
  const module = await WebAssembly.compile(bytes(wasm))
  const exports = new Set(WebAssembly.Module.exports(module).filter(e=>e.kind==='function').map(e=>e.name))
  const style = document.createElement('style')
  style.textContent = files['style.css']
  document.head.append(style)
  const template = document.createElement('template')
  template.innerHTML = files['view.html']
  const root = template.content
  if (root.querySelector('gpuview,webview,script,iframe,object,embed,template,svg,math,base,meta,link'))
    throw Error('Unsupported DOM template. Use the GPU renderer for custom surfaces.')
  const bindings = new Map(), fields = new Map(), encoder = new TextEncoder()
  function bind(name,update) {
    if (!bindings.has(name)) bindings.set(name,[])
    bindings.get(name).push(update)
  }
  const walker = document.createTreeWalker(root,NodeFilter.SHOW_TEXT)
  const texts=[]
  while(walker.nextNode()) texts.push(walker.currentNode)
  for(const node of texts) {
    const parts=node.data.split(/\{([A-Za-z_]\w*)\}/)
    if(parts.length===1) continue
    node.replaceWith(...parts.map((text,i)=>{
      const part=document.createTextNode(i%2?'':text)
      if(i%2) bind(text,value=>{part.data=String(value)})
      return part
    }))
  }
  for(const el of root.querySelectorAll('*')) {
    if(el.id && el.matches('input,textarea,select')) fields.set(el.id,el)
    for(const {name,value} of Array.from(el.attributes)) {
      const key=/^\{([A-Za-z_]\w*)\}$/.exec(value)?.[1]
      if(name.startsWith('on')) {
        el.removeAttribute(name)
        if(!key || !exports.has(key) || !/^on(click|input|change|submit|focus|blur|keydown|keyup)$/.test(name))
          throw Error('Unsupported event binding '+name)
        el.addEventListener(name.slice(2),e=>{
          if(name==='onsubmit') e.preventDefault()
          send(key)
        })
      } else if(key) {
        el.removeAttribute(name)
        if(name.startsWith('class:')) bind(key,v=>el.classList.toggle(name.slice(6),!!v))
        else if(['checked','disabled','hidden','readonly','required'].includes(name))
          bind(key,v=>el.toggleAttribute(name,!!v))
        else if(name==='value') bind(key,v=>{el.value=String(v)})
        else if(/^(title|placeholder|aria-[\w-]+|data-[\w-]+)$/.test(name))
          bind(key,v=>el.setAttribute(name,String(v)))
        else throw Error('Unsupported attribute binding '+name)
      }
    }
  }
  const url=URL.createObjectURL(new Blob([bytes(assets['guest.js'])],{type:'text/javascript'}))
  const worker=new Worker(url)
  let dead=false, pending=0, timer
  function fault(message) {
    dead=true
    clearTimeout(timer)
    worker.terminate()
    document.body.textContent='Spark failed to start. '+message
  }
  function arm(){timer=setTimeout(()=>fault('Worker timeout'),2000)}
  function send(event,args) {
    if(dead) return
    if(pending>=64) return fault('Too many pending actions')
    if(!pending++) arm()
    const init=event==='start'
    worker.postMessage({event,args,module:init?module:undefined,state:{},
      snapshot:init?{files:new Map()}:undefined,
      fields:new Map(Array.from(fields,([key,el])=>[key,encoder.encode(el.value)]))})
  }
  worker.onerror=e=>fault(e.message)
  worker.onmessage=({data})=>{
    if(root.childNodes.length) URL.revokeObjectURL(url)
    if(data.error) return fault(data.error)
    if(data.timerComplete) return send('@timer',[data.timerComplete])
    if(data.httpComplete) return send(data.httpComplete.handler,[data.httpComplete.id])
    clearTimeout(timer)
    if(--pending) arm()
    for(const {kind,name,value} of data.commands) {
      if(kind==='window') document.title=name
      if(kind==='setValue' && fields.has(name)) fields.get(name).value=value
      if(kind==='signal') for(const update of bindings.get(name)||[]) update(value)
      if(kind==='openExternal' && name.startsWith('spark-share:'))
        navigator.share?.({text:name.slice(12)}).catch(()=>{})
    }
    if(root.childNodes.length) document.body.replaceChildren(root)
  }
  document.addEventListener('visibilitychange',()=>{
    const handler=document.hidden?'onSuspend':'onResume'
    if(exports.has(handler)) send(handler)
  })
  send('start')
}
