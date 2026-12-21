// The browser's drag threshold can precede the next captured pointer move.
// Let the engine own the gesture, including vetoes and all internal drops.
// Only this surface's trusted primary mouse press can start a text export.
export function mountTextDrag(root,ui,listen,flush,invalidate,release){
  let pointer,offer,active=false,transferred=false
  function reset(){
    pointer=offer=undefined
    active=transferred=false
    root.removeAttribute('draggable')
  }
  function arm(e){
    reset()
    if(!e.isTrusted || !e.isPrimary || e.button!==0 || e.pointerType!=='mouse' ||
       (e.target!==root && !(e.target.tagName==='CANVAS' && e.target.parentNode===root)) ||
       !ui.canDragText?.())return
    pointer=e.pointerId
    root.draggable=true
  }
  function provide(text,effect){
    if(pointer===undefined || active || offer || !ui.canDragText() || !text || text.length>65536 ||
       text.includes('\0') || !['copy','copyMove'].includes(effect))return
    offer={text,effect}
  }
  listen('dragstart',e=>{
    if(e.target!==root || pointer===undefined)return
    const data=e.dataTransfer
    e.stopPropagation()
    try{
      if(!e.isTrusted || e.defaultPrevented || !data || !ui.startTextDrag())return
      // DataTransfer is writable only while dispatching dragstart. The
      // normal scheduled frame will render the results after we return.
      flush()
      if(!offer || !ui.canDragText())return
      // Never let the browser snapshot the whole surface for the drag image.
      const image=document.createElement('canvas')
      image.width=18
      image.height=20
      const ctx=image.getContext('2d')
      ctx.fillStyle='#eff1f5'
      ctx.fillRect(1,1,16,18)
      ctx.strokeStyle='#59616d'
      ctx.strokeRect(1.5,1.5,15,17)
      ctx.fillStyle='#59616d'
      for(const y of [5,9,13])ctx.fillRect(4,y,10,1)
      data.clearData()
      data.setDragImage(image,3,3)
      data.effectAllowed=offer.effect
      data.setData('text/plain',offer.text)
      active=true
      offer=undefined
      invalidate()
    }finally{
      if(!active){
        e.preventDefault()
        reset()
      }
    }
  })
  function transfer(e){
    if(!active || pointer!==e.pointerId)return false
    // A native drag suppresses pointer events. The engine receives the
    // remaining moves through dragover and one release or cancellation.
    transferred=true
    return true
  }
  function route(e){
    if(!active || !e.isTrusted || !e.dataTransfer)return
    transferred=true
    const r=root.getBoundingClientRect(),drop=e.type==='drop'
    e.preventDefault()
    e.stopPropagation()
    if(!ui.hasInternalDrag()){
      e.dataTransfer.dropEffect='none'
      return
    }
    ui.pointerInput(drop?2:0,e.clientX-r.left,e.clientY-r.top,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,e.timeStamp/1000)
    if(drop){
      reset()
      release()
    }else{
      const copy=e.dataTransfer.effectAllowed==='copy' || e.ctrlKey || e.altKey
      e.dataTransfer.dropEffect=ui.acceptsInternalDrop()?(copy?'copy':'move'):'none'
    }
    invalidate()
  }
  listen('dragenter',route)
  listen('dragover',route)
  listen('drop',route)
  listen('dragend',e=>{
    if(!active || !e.isTrusted || e.target!==root)return
    // Some platforms decline to take the drag, immediately send dragend
    // and keep delivering captured pointer events. Continue those normally.
    const fallback=!transferred && e.dataTransfer?.dropEffect==='none' && root.hasPointerCapture(pointer)
    reset()
    if(!fallback){
      ui.pointerInput(4,0,0,false,false,false,false,e.timeStamp/1000)
      release()
      invalidate()
    }
  })
  return {arm,provide,reset,transfer,get armed(){return pointer!==undefined}}
}
