import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {loadUI,createWindowRenderer} from './surface.js'
import {gpuCanvas,reportRenderer} from '../webgpu.js'
import {createSurface} from '../../hop/runtime.js'

// Use the real loader and engine with isolated asset responses and GPU stubs.
const file=process.env.SPARK_BROWSER_OUT
  ? process.env.SPARK_BROWSER_OUT+'/ui.wasm'
  : new URL('../../../ui-core/zig-out/browser/ui.wasm',import.meta.url)
const wasm=readFileSync(file)
const font=readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))
const base='https://fixture.invalid/'
let shaders=0
globalThis.fetch=async url=>{
  if(url.pathname==='/ui.wgsl'){shaders++;return new Response('shader')}
  return new Response(url.pathname==='/ui.wasm'?wasm:font)
}
const gpu={requestAdapter:async()=>null}
Object.defineProperty(globalThis,'navigator',{value:{},configurable:true})
assert.equal((await loadUI(base)).fallbackReason,'webgpu-unavailable')
navigator.gpu=gpu
assert.equal((await loadUI(base,{cpu:true})).fallbackReason,'forced')
assert.equal(shaders,0)
assert.equal((await loadUI(base)).fallbackReason,'adapter-unavailable')
gpu.requestAdapter=async()=>{throw Error('driver details')}
assert.equal((await loadUI(base)).fallbackReason,'adapter-unavailable')
gpu.requestAdapter=async()=>({requestDevice:async()=>{throw Error('private device name')}})
assert.equal((await loadUI(base)).fallbackReason,'init-failed')
gpu.getPreferredCanvasFormat=()=>'rgba8unorm'
gpu.requestAdapter=async()=>({requestDevice:async()=>({
  createShaderModule:()=>({}),createRenderPipelineAsync:async()=>({})
})})
const kit=await loadUI(base)
assert.ok(kit.graphics)
assert.equal(kit.fallbackReason,undefined)

// The GPU device can initialize while acquiring a canvas context still fails.
const host={style:{},append(){},prepend(){}}
globalThis.document={createElement:()=>({
  style:{},setAttribute(){},remove(){},
  getContext:type=>type==='webgpu'?null:{putImageData(){}}
})}
globalThis.ImageData=class {}
globalThis.cancelAnimationFrame=()=>{}
const view=createSurface(kit,host)
assert.ok(view.ui.mount(...view.copy('<div>Hello</div>'),...view.copy('')))
assert.equal(view.paint(80,40,1),'CPU')
assert.equal(view.fallbackReason,'init-failed')
view.dispose()
const shared=createWindowRenderer(host,kit)
const region=shared.attach(host,()=>{},{})
assert.equal(region.renderer,'CPU')
assert.equal(region.fallbackReason,'init-failed')
region.dispose()
shared.dispose()

// The real Wasm engine owns invalidation. Observe work at the WebGPU
// boundary without a physical adapter or a browser event loop.
{
  globalThis.GPUTextureUsage={TEXTURE_BINDING:1,COPY_DST:2,RENDER_ATTACHMENT:4}
  globalThis.GPUBufferUsage={UNIFORM:1,COPY_DST:2,STORAGE:4}
  let submissions=0,acquired=0,writes=0,copies=0,throwOnSubmit=false,lose
  const texture=()=>({createView:()=>({}),destroy(){}})
  const clears=[],starts=[]
  const pass={setPipeline(){},setBindGroup(){},draw(n,count,v,first){starts.push(first)},end(){}}
  const device={
    lost:new Promise(resolve=>{lose=resolve}),
    limits:{maxTextureDimension2D:8192},
    createTexture:texture,createSampler:()=>({}),createBindGroup:()=>({}),
    createBuffer:({size})=>({size,destroy(){}}),
    createCommandEncoder:()=>({beginRenderPass({colorAttachments:[color]}){
      if(color.loadOp==='clear')clears.push([...color.clearValue])
      return pass
    },finish:()=>({})}),
    queue:{writeBuffer(){writes++},writeTexture(){writes++},submit(){
      if(throwOnSubmit)throw Error('submission failed')
      submissions++
    }},
  }
  const context={configure(){},unconfigure(){},getCurrentTexture(){acquired++;return texture()}}
  const canvases=[]
  document.createElement=()=>{
    const el={style:{},remove(){},getContext(type,options){
      if(type==='webgpu')return context
      if(!options)return {putImageData(){copies++}}
    }}
    canvases.push(el)
    return el
  }
  const graphics={device,format:'rgba8unorm',pipeline:{getBindGroupLayout:()=>({})}}
  const v=createSurface({...kit,graphics},host),{ui,copy}=v
  assert.ok(ui.mount(...copy('<div>Hello</div>'),...copy('body{margin:0}div{width:80px;height:40px;background:red}')))
  const node=ui.findView(...copy('div'))
  function draw(count,w=80,h=40,scale=1){
    const start=[submissions,acquired,writes]
    assert.equal(v.paint(w,h,scale),'WebGPU')
    assert.equal(submissions-start[0],count)
    assert.equal(acquired-start[1],count)
    assert.equal(writes>start[2],!!count)
  }
  draw(1)
  assert.deepEqual(clears[0],[1,1,1,1])
  assert.equal(starts[0],1,'opaque background rendered by the initial clear')
  draw(0)
  ui.setTransparent(true)
  draw(1)
  assert.deepEqual(clears.at(-1),[0,0,0,0])
  assert.equal(starts.at(-1),0,'transparent canvas keeps the complete primitive stream')
  ui.setTransparent(false)
  ui.styleProperty(node,...copy('opacity'),...copy('0.5'))
  draw(1)
  assert.deepEqual(clears.slice(-2),[[1,1,1,1],[0,0,0,0]],'child opacity targets still clear to transparent')
  ui.styleProperty(node,...copy('opacity'),...copy('1'))
  ui.styleProperty(node,...copy('background-color'),...copy('green'))
  draw(1)
  draw(0)
  ui.setTransparent(true)
  draw(1)
  ui.setTransparent(false)
  draw(1)
  // An intervening legacy or CPU submission cannot establish GPU reuse.
  assert.ok(ui.drawLayers(80,40,1,8192,8))
  draw(1)
  assert.ok(ui.frame(80,40,1))
  draw(1)
  device.limits.maxTextureDimension2D=4096
  draw(1)
  draw(0)
  draw(1,100)
  draw(1,100,40,2)
  draw(0,100,40,2)
  draw(1)
  canvases[0].hidden=true
  draw(1)
  canvases[0].width=0
  draw(1)
  v.suspend()
  draw(1)
  draw(0)
  // A replaced texture or font can change pending GPU resources without
  // the document asking for a new display list.
  const key='slot:fixture'
  assert.ok(ui.mount(...copy('<img src="slot:fixture" style="position:absolute;top:0;left:0;width:5px;height:5px">'),...copy('')))
  const payload=new Uint8Array([...new TextEncoder().encode(key),255,0,0,255])
  assert.ok(ui.setImage(...copy(payload),key.length,1,1))
  draw(1)
  assert.equal(ui.imageCount(),1)
  payload[key.length]=0
  payload[key.length+1]=255
  assert.ok(ui.setImage(...copy(payload),key.length,1,1))
  draw(1)
  draw(0)
  ui.removeImage(...copy(key))
  draw(1)
  assert.ok(ui.addFont(...copy('Code'),...copy(font)))
  draw(1)
  draw(0)
  // A failed submit cannot make the next invocation skip the changed frame.
  ui.styleProperty(node,...copy('background-color'),...copy('blue'))
  throwOnSubmit=true
  assert.throws(()=>v.paint(80,40,1),/submission failed/)
  throwOnSubmit=false
  draw(1)
  draw(0)
  // Unsupported filters must keep using the software canvas until cleared.
  ui.styleProperty(node,...copy('filter'),...copy('blur(2px)'))
  assert.equal(v.paint(80,40,1),'CPU')
  assert.ok(copies>0)
  assert.equal(v.paint(80,40,1),'CPU')
  ui.styleProperty(node,...copy('filter'),...copy('none'))
  draw(1)
  draw(0)
  const extra=ui.newDocument()
  ui.useDocument(0)
  draw(1)
  draw(1)
  ui.dropDocument(extra)
  draw(1)
  draw(0)
  const before=copies
  lose()
  await Promise.resolve()
  assert.equal(v.paint(80,40,1),'CPU')
  assert.equal(v.fallbackReason,'device-lost')
  assert.ok(copies>before)
  v.dispose()
}

const attrs=new Map()
let writes=0
const root={
  getAttribute:k=>attrs.get(k),
  setAttribute(k,v){writes++;attrs.set(k,v)},
  removeAttribute(k){writes++;attrs.delete(k)}
}
reportRenderer(root,'CPU','frame-unsupported')
reportRenderer(root,'CPU','frame-unsupported')
assert.equal(writes,2,'unchanged frames should not mutate the DOM')
reportRenderer(root,'CPU','private device name')
assert.equal(attrs.get('data-renderer-fallback'),'unknown')
reportRenderer(root,'WebGPU')
assert.deepEqual([...attrs],[['data-renderer','WebGPU']])
// Track full-size opacity textures, excluding atlases and retained backing.
globalThis.GPUTextureUsage={RENDER_ATTACHMENT:1,TEXTURE_BINDING:2,COPY_DST:4,COPY_SRC:8}
globalThis.GPUBufferUsage={UNIFORM:1,COPY_DST:2,STORAGE:4}
for (const retained of [false,true]) {
  const live=new Set()
  let allocations=0,binding,atlas,atlasAllocations=0,bound,uploads=0,destroyed=0
  const draws=[]
  const noop=()=>{}
  const device={
    queue:{writeBuffer:noop,submit:noop,writeTexture({texture}){assert.equal(texture,atlas);uploads++}},
    limits:{maxTextureDimension2D:8192},
    createBuffer:({size})=>({size,destroy:noop}),
    createBindGroup({entries}) {
      if(entries.length>3){bound=entries[3].resource;return {}}
    },
    createSampler:noop,
    createTexture({size:[width,height],usage,format}) {
      const texture={width,height,createView:()=>texture,destroy(){
        live.delete(texture)
        if(texture===atlas)destroyed++
      }}
      if(width===1024&&height===1024&&format==='rgba8unorm'){atlas=texture;atlasAllocations++}
      if(usage===3){live.add(texture);allocations++}
      return texture
    },
    createCommandEncoder:()=>({copyTextureToTexture:noop,finish:noop,
      beginRenderPass:()=>({setPipeline:noop,end:noop,
        setBindGroup(i,group){if(i===1)binding=group},
        draw(n,count,v,first){draws.push([first,count,binding])},
      })}),
  }
  const canvas={width:1280,height:800,getContext:()=>({
    configure:noop,unconfigure:noop,getCurrentTexture:()=>({createView:noop})
  })}
  const target=gpuCanvas(canvas,{device,pipeline:{getBindGroupLayout:noop}},{retained})
  function frame(...layers){
    target.draw(new Uint8Array(4*224),1,null,null,null,layers.length?layers:null)
    if(retained){target.draw(new Uint8Array(224),1);target.present()}
  }
  frame(0,1,0,1,1,0,2,0)
  assert.equal(live.size,2)
  frame(0,1,1,0)
  assert.equal(live.size,1)
  assert.equal(allocations,2,'reuse the shallow texture across regions and frames')
  frame()
  assert.equal(live.size,0,'the last overlay closed')
  assert.equal(atlasAllocations,0)
  assert.equal(bound.width,1)
  for(let x=0;x<2;x++){
    target.upload(1,x,0,1,1,new Uint8Array(4))
    frame()
    assert.equal(atlasAllocations,1)
    assert.equal(bound,atlas,'the same-sized draw must rebind after the first color glyph')
  }
  assert.equal(uploads,2)
  frame(0,1,1,0)
  assert.equal(target.paint({drawLayers:()=>0},1280,800,1),false)
  assert.equal(live.size,0,'CPU fallback')
  draws.length=0
  const batch={
    records:[1,1,0,0,0,0, 3,1,0,0,0,0, 5,2,0,0,0,0, 8,1,0,0,0,0],
    cache:new Map([[1,{binding:'a'}],[2,{binding:'b'}]]),
  }
  target.draw(new Uint8Array(10*224),1,null,null,batch)
  assert.deepEqual(draws.splice(0),[[0,5,'a'],[5,3,'b'],[8,2,'a']],
    'merge text and repeated images up to the next texture')
  target.draw(new Uint8Array(10*224),1,null,null,batch,[2,1,6,0])
  assert.deepEqual(draws.splice(0),[[0,2,'a'],[2,3,'a'],[5,1,'b'],[6,1,undefined],[7,3,'a']],
    'opacity boundaries and the layer composite still split runs')
  target.dispose()
  assert.equal(destroyed,1)
}
// Exercise standalone RGBA presentation with the WebGPU command
// boundary stubbed. Prim records follow render/ui.wgsl.
{
  const noop=()=>{}
  const scissors=[],writes=[]
  let copies=0,atlas=0,live=0,fail=false
  const device={
    limits:{maxTextureDimension2D:8192},
    queue:{writeBuffer(buffer, offset, bytes){
      if (buffer.size>32) writes.push([offset,bytes.byteLength])
    },writeTexture(){atlas++},submit(){if(fail)throw Error('device error')}},
    createTexture({size:[width,height],usage}){
      const retained=usage & GPUTextureUsage.COPY_SRC
      if(retained)live++
      return {width,height,createView:noop,destroy(){if(retained)live--}}
    },
    createBuffer:({size})=>({size,destroy:noop}),
    createBindGroup:noop,createSampler:noop,
    createCommandEncoder:()=>({finish:noop,copyTextureToTexture(){copies++},
      beginRenderPass:()=>({setPipeline:noop,setBindGroup:noop,end:noop,draw:noop,
        setScissorRect(...rect){scissors.push(rect)},
      }),
    }),
  }
  const canvas={width:1280,height:800,getContext:()=>({
    configure:noop,unconfigure:noop,getCurrentTexture:()=>({createView:noop})
  })}
  const target=gpuCanvas(canvas,{device,pipeline:{getBindGroupLayout:noop}})
  const data=new Float32Array(56*10)
  const ui={memory:{buffer:data.buffer},data:()=>0,drawFullCanvas:()=>data.byteLength}
  const frame=(reuse=true)=>{
    scissors.length=writes.length=copies=0
    assert.ok(target.paint(ui,canvas.width,canvas.height,1,undefined,undefined,reuse))
    assert.ok(copies<=1)
  }
  function quad(index,x,y,w,h){
    data.set([x,y,w,h],56*index)
    data.set([1,0,0,1,0,0],56*index+32)
    data[56*index+15]=1
  }
  quad(0,0,0,1280,800)
  for(let i=1;i<10;i++)quad(i,100*i,50,40,40)
  frame()
  assert.equal(live,0,'a static viewport needs no backing copy')
  data[56+12]=0.1
  frame()
  assert.equal(live,1,'a sparse change establishes the retained texture')
  data[56+12]=0.2
  data[56*2+12]=0.4
  data[56*2]=144
  data[56*9+12]=0.6
  frame()
  assert.deepEqual(scissors,[[98,48,144,44],[898,48,44,44]],'old and new positions, including a merged neighbor')
  assert.deepEqual(writes,[[224,448],[9*224,224]])
  assert.equal(copies,1)
  data[56+36]=400
  frame()
  assert.equal(scissors.length,2,'a jump restores both old and new regions')
  const lut=new Uint8Array(1024)
  target.upload(2,0,0,256,1,lut)
  data[56+36]=401
  frame()
  assert.equal(copies,0,'a changed gradient map forces a full redraw')
  target.upload(2,0,0,256,1,lut)
  assert.equal(atlas,1,'stable gradient map is not uploaded again')
  data[56+36]=402
  frame()
  assert.equal(copies,1)
  lut[3]=100
  target.upload(2,0,0,256,1,lut)
  data[56+36]=403
  frame()
  assert.equal(atlas,2)
  assert.equal(copies,0,'LUT snapshot is independent of WASM memory')
  for(let i=1;i<10;i++)quad(i,100*i,50,40,40)
  frame()
  for(let i=1;i<10;i++)data[56*i+12]=0.7
  frame()
  assert.equal(live,0,'too many dirty rectangles redraw directly')
  quad(1,0,0,1200,720)
  frame()
  assert.equal(live,0,'large updates bypass retention')
  data[56*3+12]=0.4
  frame()
  assert.equal(live,1)
  data[56*3+12]=0.2
  fail=true
  assert.throws(()=>frame(),/device error/)
  fail=false
  data[56*3+12]=0.1
  frame()
  assert.equal(live,0,'a failed submission cannot seed another sparse frame')
  target.dispose()
}
console.log('GPU UI renderer diagnostics passed')
