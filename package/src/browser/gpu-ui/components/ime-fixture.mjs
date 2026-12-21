import {mountSpark} from '../spark.js'

// Issue one DSP1 document update without a guest compiler or application.
export async function imeFixture(host,runtime,fields,css) {
  const keys=[],inputs=[],terminal=[]
  let effect
  const guest={
    workspace:()=>1,frame(){},put(){},globalEvent(){},packetLength:()=>12,packetPointer:()=>0,
    nextEffect(){const e=effect;effect=undefined;return e},
    effectName:e=>e.name,effectArg:e=>e.arg,effectValue:()=>'',
    input(id,value,key,mods){inputs.push({id,value,key,mods});return key==='f' && (mods&15)===5 ? 1 : 0},
  }
  const spark=await mountSpark(host,{
    instantiate:()=>guest,runtime,css,
    error:e=>{throw e},
    shortcut(app,e){keys.push(e.key);return false},
    textInput(app,text){
      if(app!==guest)throw Error('IME routed to a different guest')
      terminal.push(text)
      return true
    },
  })
  const {ui}=spark.surface,ops=[]
  for(const [index,[id,tag,attrs]] of fields.entries()) {
    const handle=index+1
    ops.push([1,handle,tag],[3,handle,0,0],[6,handle,'id',id])
    for(const [k,v] of Object.entries(attrs))ops.push([6,handle,k,v])
    for(const event of ['input','beforeinput','keydown','keyup','click'])ops.push([8,handle,event,ops.length+1])
    if('data-code-editor' in attrs)ops.push([8,handle,'format',ops.length+1])
  }
  const bytes=[]
  const word=n=>bytes.push(n&255,n>>8&255,n>>16&255,n>>>24)
  word(0x31505344);word(0);word(ops.length)
  for(const part of ops.flat()){
    if(typeof part==='number')word(part)
    else{
      const data=new TextEncoder().encode(part)
      word(data.length)
      bytes.push(...data)
    }
  }
  const p=ui.alloc(bytes.length)
  new Uint8Array(ui.memory.buffer,p,bytes.length).set(bytes)
  new DataView(ui.memory.buffer).setUint32(p+4,bytes.length,true)
  if(!ui.applyPatch(p,bytes.length))throw Error('IME fixture patch failed')
  spark.surface.invalidate()
  return {spark,keys,inputs,terminal,requestFocus(arg,name='focus'){effect={name,arg};spark.schedule()}}
}
