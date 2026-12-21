// Trusted host integrations (webviews, native media and remote displays) supply
// elements. A guest can place a placeholder, never create host DOM or set a URL.
// Use a sibling of the input surface to keep the two focus and event paths apart.
export function createHostOverlays(host,ui,find){
  const previous=new Set(), visible=new Set()
  let dead=false
  function geometry(id,backdrop){
    if(dead)return null
    const node=find(id)
    const at=node && ui.viewBounds(node)
    if(!at)return null
    const [x,y,w,h]=new Float32Array(ui.memory.buffer,at,4)
    if(!(w>0 && h>0) || ![x,y,w,h].every(Number.isFinite))return null
    // A hit mask can be fragmented by a floating panel, menu or splitter.
    // Clip in content coordinates, never resize/reload the underlying iframe.
    // Only a trusted host may opt in to painting an inert element behind
    // a specific translucent hit target. Keep clipping all other popups.
    const ptr=backdrop ? ui.overlayRectsBehind?.(node,find(backdrop)) : ui.overlayRects?.(node)
    if(!ptr)return null
    const n=new Float32Array(ui.memory.buffer,ptr,1)[0]
    if(!Number.isInteger(n) || n<1 || n>127)return null
    const mask=new Float32Array(ui.memory.buffer,ptr+16,n*4)
    const rects=[]
    for(let i=0;i<mask.length;i+=4){
      const l=Math.max(0,mask[i]-x),t=Math.max(0,mask[i+1]-y)
      const r=Math.min(w,mask[i]-x+mask[i+2]),b=Math.min(h,mask[i+1]-y+mask[i+3])
      if(r>l && b>t)rects.push({x:l,y:t,width:r-l,height:b-t})
    }
    return rects.length ? {x,y,width:w,height:h,rects} : null
  }
  function place(id,element,backdrop){
    if(backdrop && (!element.inert || element.style.pointerEvents!=='none'))return false
    const bounds=geometry(id,backdrop)
    if(!bounds)return false
    const {x,y,width:w,height:h,rects}=bounds
    let path=''
    for(const {x:l,y:t,width,height} of rects)path+='M'+l+' '+t+'H'+(l+width)+'V'+(t+height)+'H'+l+'Z'
    const style=element.style
    if(!previous.has(element)){
      if(host.style && !host.style.position && getComputedStyle(host).position==='static')host.style.position='relative'
      Object.assign(style,{position:'absolute',margin:'0',border:'0',boxSizing:'border-box'})
    }
    const clip='path("'+path+'")'
    for(const [key,value] of Object.entries({left:x+'px',top:y+'px',width:w+'px',height:h+'px',clipPath:clip})){
      if(style[key]!==value)style[key]=value
    }
    if(element.parentNode!==host)host.append(element)
    if(element.hidden)element.hidden=false
    visible.add(element)
    return true
  }
  return {
    geometry:id=>geometry(id),place,
    finish(){
      for(const el of previous)if(!visible.has(el))el.hidden=true
      previous.clear()
      for(const el of visible)previous.add(el)
      visible.clear()
    },
    dispose(){
      dead=true
      for(const el of [...previous,...visible])el.remove()
      previous.clear()
      visible.clear()
    }
  }
}
