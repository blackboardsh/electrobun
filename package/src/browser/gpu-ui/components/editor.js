// The editing model (including IME, selection and bounded undo) lives in
// the Zig engine. Keep one live field and swap documents without sharing undo.
export function codeEditor(id = 'editor', onInput = () => {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid editor ID')
  const selector = '#' + id
  let host, starts, position
  const decoder = new TextDecoder()
  return {
    html: '<textarea id="'+id+'" data-code-editor wrap="off" aria-label="Source code" oninput={'+id+'Input}></textarea>',
    css: selector+'{font-family:Code,monospace;font-size:14px;white-space:pre;line-height:20px;overflow:auto;}',
    actions: { [id+'Input']:()=>{ starts = position = undefined; onInput() } },
    attach(surface) { host = surface },
    focus() { host.focus(selector) },
    load(text,language='') { starts = position = undefined; host.load(selector,text,language) },
    value() { return host.field(selector) },
    position() {
      const ui = host.ui
      const p = ui.fieldInfo(host.node(selector))
      const [start,length,,caret,top] = new Uint32Array(ui.memory.buffer,p,5)
      const bytes = new Uint8Array(ui.memory.buffer,start,length)
      if (!starts) {
        starts = [0]
        for (let i=0; i<length; i++) if (bytes[i]===10) starts.push(i+1)
      }
      if (position?.caret !== caret) {
        let lo=0, hi=starts.length
        while (lo+1<hi) {
          const mid=(lo+hi)>>>1
          if (starts[mid]<=caret) lo=mid
          else hi=mid
        }
        let column=1
        for (const char of decoder.decode(bytes.subarray(starts[lo],caret))) column++
        position={caret,line:lo+1,column,lines:starts.length}
      }
      return {...position,top}
    }
  }
}
