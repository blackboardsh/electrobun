// Run against the two shipping-format Wasm files without a DOM or browser.
import assert from 'node:assert/strict'
import fs from 'node:fs'
import {resolve} from 'node:path'
import {pathToFileURL} from 'node:url'
// SPARK_OUT names a compiled Dash directory. Set SPARK_TEST_BINDINGS to
// its generated AS loader and optionally DASH_SPARK_DIR to Dash source for
// the two-machine tree fixture. Pass a UI Wasm path to compare engine builds.
// Times cover semantics() only, not JS parsing, DOM, native AX or rendering.
const out=process.env.SPARK_OUT
const {surface}=await import(pathToFileURL(resolve(import.meta.dirname,'../gpu-ui/surface.js')))
const {instantiate}=await import(pathToFileURL(resolve(process.env.SPARK_TEST_BINDINGS)))
const get=n=>fs.readFileSync(resolve(out,n))
const app=await instantiate(new WebAssembly.Module(get('dash.wasm')),{})
const dec=new TextDecoder()
const {ui,copy}=surface(new WebAssembly.Module(process.argv[2]?fs.readFileSync(process.argv[2]):get('ui.wasm')),get('font.ttf'),id=>{
  const p=ui.patchEvent(),buf=ui.memory.buffer,[v,n,k,m,mods,x,y,b]=new Int32Array(buf,p,12)
  const t=(p,n)=>dec.decode(new Uint8Array(buf,p,n))
  ui.patchResult(app.input(id,t(v,n),t(k,m),mods,x,y,b))
},()=>{})
assert.ok(ui.addFont(...copy('Code'),...copy(get('mono.ttf'))))
assert.ok(ui.mount(...copy(''),...copy(get('style.css'))))
const r=app.workspace(),put=(s,obj)=>{for(const [k,v] of Object.entries(obj))app.put(s,k,String(v))}
put(r,{windowId:'local',currentPaneId:'first',isDesktop:false,showSidebar:true,canTry:false,viewportWidth:1280,viewportHeight:800,platform:'MacIntel',systemTheme:'light',windowStartupSettled:true})
put(app.child(r,'rootPane'),{id:'first',type:'pane'})
put(app.child(r,'launchUrl'),{pathname:'/'})
put(app.child(r,'assets'),JSON.parse(get('icons.json')))
put(app.child(app.child(r,'appSettings'),'appearance'),{theme:'system'})
let host,acct
if(process.env.DASH_SPARK_DIR){
 const load=name=>import(pathToFileURL(resolve(process.env.DASH_SPARK_DIR,name)))
 const {createFilesHost}=await load('filesHost.mjs')
 const {createAccountHost}=await load('accountHost.mjs')
 const machines=['A','B'].map(id=>({id,machineId:id,name:id,status:'online',projectRoot:'/project',roots:[{path:'/project'}]}))
 acct=createAccountHost({
   snapshot:()=>({machines,revision:1,workspaceId:'fixture',userId:'me'}),
   async invoke(id,method){
     assert.equal(method,'getNode')
     return {type:'dir',children:Array.from({length:1000},(_,i)=>'item'+i+'.ts'),childKinds:{}}
   },
   observe(){return ()=>{}}
 })
 put(r,{signedIn:true,userId:'me',accountId:'me'})
 host=createFilesHost(acct)
 await host.init(app,r,()=>{})
}
const pane=app.child(r,'rootPane')
const tab=app.appendRow(pane,'tabs')
put(tab,{id:'src',type:'file',path:'/fixture.ts',instanceMachineId:'A',paneId:'first',
 projectPath:'/',content:"const greeting = 'Hello'\n".repeat(100),isModelReady:true})
put(pane,{currentTabId:'src'})
put(r,{activeTabId:'src'})
let tick=0
function frame(){
 app.frame()
 const bytes=new Uint8Array(app.memory.buffer,app.packetPointer(),app.packetLength())
 assert.ok(ui.applyPatch(...copy(bytes)))
 for(let req;(req=app.nextEffect())!=null;){}
 ui.setFrameTime(++tick,0)
 ui.drawLayers(1280,800,1,8192,8)
}
function measure(label,step,n=50){
 const times=[]
 let updates=0,total=0,nodes=0
 for(let i=0;i<n;i++){
   step(i)
   const start=performance.now(), ptr=ui.semantics()
   times.push(performance.now()-start)
   if(!ptr) continue
   const data=new DataView(ui.memory.buffer)
   const count=data.getUint32(ptr,true)
   let off=ptr+4
   for(let j=0;j<count;j++){
     off+=40
     for(let k=0;k<3;k++)off+=4+data.getUint32(off,true)
   }
   updates++
   nodes=count
   total+=off-ptr
 }
 times.sort((a,b)=>a-b)
 console.log({label,n,updates,nodes,bytesPerFrame:total/n,medianUS:Math.round(times[n>>1]*1000)})
}
frame()
const id=ui.findView(...copy('#dash-editor-src'))
assert.ok(id)
ui.focusNode(id)
frame()
measure('initial',frame,1)
measure('idle',()=>{})
measure('hover',i=>{ui.pointerInput(0,50,i%2?138:165,0,0,0,0,tick);frame()})
measure('edit',i=>{ui.editKey(...copy('x'),false,false,true,false,false);frame()})

host?.dispose()
acct?.dispose()
