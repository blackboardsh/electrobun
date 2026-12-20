// The editing model (including IME, selection and bounded undo) lives in
// the Zig engine. Keep one live field and swap documents without sharing undo.
export function codeEditor(id = 'editor', onInput = () => {}) {
  if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(id)) throw Error('Invalid editor ID')
  const selector = '#' + id
  let host
  return {
    html: '<textarea id="'+id+'" data-code-editor wrap="off" aria-label="Source code" oninput={'+id+'Input}></textarea>',
    css: selector+'{font-family:Code,monospace;font-size:14px;white-space:pre;line-height:20px;overflow:auto;}',
    actions: { [id+'Input']:()=>{ onInput() } },
    attach(surface) { host = surface },
    focus() { host.focus(selector) },
    load(text,language='') { host.load(selector,text,language) },
    setDiagnostics(expected, ranges) {
      return host.setEditorDiagnostics(selector, expected, ranges)
    },
    applyCompletion(expected, replacement, caret, limit=8*1024*1024) {
      return host.applyEditorCompletion(selector, expected, replacement, caret, limit)
    },
    applyFormat(expected, formatted, limit=8*1024*1024) {
      return host.applyEditorFormat(selector, expected, formatted, limit)
    },
    value() { return host.field(selector) },
    get searchable() { return typeof host?.ui.editorCommand === 'function' },
    hasConflict() { return !!host?.ui.editorHasConflict?.(host.node(selector)) },
    command(action, query, replacement='', exact=false, limit=8*1024*1024) {
      const op=['next','previous','replace','all','go','conflict','current','incoming','both'].indexOf(action)
      if(op<0)throw Error('Unknown editor command')
      return host.editorCommand(selector,op,query,replacement,exact,limit)
    },
    position() {
      const ui = host.ui
      const id = host.node(selector)
      const p = ui.editorPosition(id)
      if (!p) throw Error('Editor position unavailable')
      const [line,column,lines,caret,top] = new Uint32Array(ui.memory.buffer,p,5)
      return {line,column,lines,caret,top,selections:ui.editorSelectionCount?.(id) ?? 1}
    }
  }
}
