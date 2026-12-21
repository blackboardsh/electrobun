// The engine returns a stable pointer to a static CSS keyword, including
// for shared Wasm documents. Only cross the string boundary on a change.
const current = new WeakMap()
const decoder = new TextDecoder()
export function syncCursor(root, ui) {
  const ptr = ui.cursorName?.()
  if (!ptr || current.get(root) === ptr) return
  const bytes = new Uint8Array(ui.memory.buffer, ptr, Math.min(32, ui.memory.buffer.byteLength - ptr))
  const end = bytes.indexOf(0)
  if (end <= 0) return
  root.style.cursor = decoder.decode(bytes.subarray(0, end))
  current.set(root, ptr)
}
