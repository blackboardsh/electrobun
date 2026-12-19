// A self-contained page runs directly in WKWebView / Android WebView. The
// optional Spark main process runs separately in the standard guest worker.
import { readFile } from 'node:fs/promises'

async function startSpark({ wasm, guest }) {
  const bytes = s => Uint8Array.from(atob(s), c => c.charCodeAt(0))
  const url = URL.createObjectURL(new Blob([bytes(guest)], {type:'text/javascript'}))
  const worker = new Worker(url)
  const bridge = window.electrobunMobile
  let ready = false
  const fail = message => {
    worker.terminate()
    clearTimeout(deadline)
    URL.revokeObjectURL(url)
    document.body.textContent = 'Could not start Spark. ' + message
  }
  const deadline = setTimeout(() => fail('Startup timed out.'), 15000)
  worker.onerror = e => fail(e.message)
  worker.onmessage = ({ data }) => {
    if (data.timerComplete) return worker.postMessage({event:'@timer', args:[data.timerComplete]})
    if (data.httpComplete) return worker.postMessage({event:data.httpComplete.handler, args:[data.httpComplete.id]})
    if (data.error) return fail(data.error)
    for (const {kind, name, value} of data.commands) {
      if (kind === 'file') bridge.persist(name,value)
      else if (kind === 'openExternal' && name.startsWith('spark-share:')) bridge.shareText(name.slice(12))
      else if (kind === 'window') document.title = name
      else if (kind === 'signal')
        window.dispatchEvent(new CustomEvent('spark:signal', { detail:{name, value} }))
      else if (kind === 'setValue') {
        const field = document.getElementById(name)
        if (field) field.value = value
      }
    }
    if (!ready) {
      clearTimeout(deadline)
      URL.revokeObjectURL(url)
      ready = true
      window.__electrobunMobileReady = true
      window.dispatchEvent(new Event('spark:ready'))
      console.info('Spark ready')
    }
  }
  const module = await WebAssembly.compile(bytes(wasm)).catch(e => fail(e.message))
  if (!module) return
  const exports = new Set(WebAssembly.Module.exports(module).filter(e => e.kind === 'function').map(e => e.name))
  window.spark = Object.freeze({
    invoke(event, ...args) {
      if (!ready || !exports.has(event) || event === 'start') throw Error('Unavailable Spark handler: ' + event)
      const fields = new Map()
      for (const field of document.querySelectorAll('input[id],textarea[id],select[id]'))
        fields.set(field.id, new TextEncoder().encode(field.value))
      worker.postMessage({event, args, fields})
    },
  })
  for (const [event, name] of [['suspend','onSuspend'],['resume','onResume']])
    if (exports.has(name)) window.addEventListener('spark:' + event, () => { if (ready) window.spark.invoke(name) })
  worker.postMessage({module, event:'start', snapshot:{files:bridge.snapshot()}})
}

export async function webviewDocument(file, payload) {
  const [source, bridge] = await Promise.all([
    readFile(file, 'utf8'), readFile(new URL('./bridge.js', import.meta.url), 'utf8'),
  ])
  if (!/^\s*(?:<!doctype html>\s*)?(?:<html(?:\s[^>]*)?>\s*)?<head>/i.test(source))
    throw Error('Start the bundled mobile webview with a document head')
  const script = payload
    ? '(' + startSpark.toString() + ')(' + JSON.stringify({wasm:payload.wasm, guest:payload.assets['guest.js']}) + ')'
    : source.includes('<html data-native-ready>') ? '' : 'window.__electrobunMobileReady = true; console.info("Spark ready")'
  // Run after application scripts have registered signal listeners. The
  // native bridge is available immediately, including inside the head.
  const header = `<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; frame-src 'none'; object-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; worker-src blob:; connect-src https:; form-action 'none'; base-uri 'none'">
${/<meta\s+name=['"]viewport['"]/i.test(source) ? '' : '<meta name="viewport" content="width=device-width,initial-scale=1">'}
<script>${bridge.replace(/<\/script/gi, '<\\/script')}</script>
<script type="module">${script.replace(/<\/script/gi, '<\\/script')}</script>`
  return source.replace(/<head>/i, head => head + header)
}
