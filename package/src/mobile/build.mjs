// Development mobile targets share the browser Spark ABI. Compile only project
// sources and copy the resulting Wasm and the runtime, never the compiler.
import { copyFileSync, readFileSync, realpathSync, writeFileSync, mkdtempSync, rmSync, mkdirSync } from 'node:fs'
import { join, resolve, dirname, sep } from 'node:path'
import { tmpdir } from 'node:os'
import { execFileSync } from 'node:child_process'
import { mobileRuntime } from './runtime.mjs'
import { webviewDocument } from './webview.mjs'
import { compile } from '../browser/hop/compiler.js'

const [, , target, entry, view, out, name, identifier, version] = process.argv
const web = target === 'web'
if (!web && target !== 'android' && target !== 'ios') throw Error('Expected android, ios or web')
if (!/^[a-zA-Z][\w-]*(?:\.[a-zA-Z][\w-]*)+$/.test(identifier)) throw Error('Invalid application identifier')
const kit = typeof SPARK_MOBILE_STAGED !== 'undefined' ? join(import.meta.dirname, 'kit') :
  process.env.SPARK_BROWSER_OUT || resolve(import.meta.dirname, '../../dist/api/hop')
const root = realpathSync(dirname(entry))
function source(file) {
  if (!/^(?:[\w-]+\/)*[\w.-]+\.ts$/.test(file) || file.split('/').includes('node_modules')) return null
  try {
    const path = realpathSync(resolve(root, file))
    return path.startsWith(root + sep) ? readFileSync(path, 'utf8') : null
  } catch (e) {
    if (e.code !== 'ENOENT' && e.code !== 'ENOTDIR') throw e
    return null
  }
}
const { renderer = 'gpu', language = 'spark', mobile = {}, device = false, release = false, upload = false, launch = false } = JSON.parse(process.argv[9] || '{}')
const dom = web && renderer === 'dom'
if (web && !['dom','gpu'].includes(renderer)) throw Error('Expected dom or gpu renderer')
const zigWeb = web && language === 'zig'
const native = language === 'spark' || zigWeb ? undefined : { language, entry }
if (web && (native || mobile.webview || launch || device || upload || release)) throw Error('Web export requires a single Spark or Zig UI surface and no native build options')
if (native && !mobile.webview) throw Error('Zig and Rust require build.mobile.webview')
if (upload && (!release || target !== 'ios')) throw Error('TestFlight requires an iOS archive')
const number = process.env.BUILD_NUMBER ?? mobile.buildNumber ?? (release ? undefined : 1)
if (!/^[1-9][0-9]{0,9}$/.test(String(number)) || Number(number)>2100000000) throw Error('Set BUILD_NUMBER or build.mobile.buildNumber to a positive integer')
function compileZigWeb() {
  const scratch = mkdtempSync(join(tmpdir(), 'electrobun-zig-web-'))
  try {
    const out = join(scratch,'app.wasm')
    execFileSync(process.env.ZIG || 'zig', [
      'build-exe','-target','wasm32-freestanding','-O','ReleaseSmall','-fno-entry','-rdynamic',
      '--dep','electrobun','-Mroot='+resolve(entry),'-Melectrobun='+join(import.meta.dirname,'web.zig'),
      '-femit-bin='+out,
    ], {stdio:'inherit'})
    return readFileSync(out)
  } finally {
    rmSync(scratch, {recursive:true,force:true})
  }
}
function compileSpark() {
  const sdk = Object.fromEntries(['index.ts','thumper.ts','thunder.ts'].map(key => [key, readFileSync(join(kit, key), 'utf8')]))
  sdk['index.ts'] += '\nexport function shareText(text:string):void { openExternal("spark-share:" + text) }\n'
  return compile(readFileSync(entry, 'utf8'), sdk, source, { optimize: true })
}
async function document() {
  if (native) return webviewDocument(resolve(mobile.webview), null)
  const wasm = zigWeb ? compileZigWeb() : await compileSpark()
  const module = await WebAssembly.compile(wasm)
  if (!WebAssembly.Module.exports(module).some(x => x.kind === 'function' && x.name === 'start'))
    throw Error(zigWeb ? 'Export fn start() void from the Zig entrypoint' : 'Export function start(): void from the Spark entrypoint')
  const payload = {
    wasm: Buffer.from(wasm).toString('base64'),
    files: mobile.webview ? {} : { 'view.html': readFileSync(view, 'utf8'), 'style.css': readFileSync(join(zigWeb ? dirname(view) : root, 'style.css'), 'utf8') },
    assets: Object.fromEntries((mobile.webview || dom ? ['guest.js'] : ['guest.js', 'ui.wasm', 'ui.wgsl', 'Roboto-Subset.ttf']).map(key => [key, readFileSync(join(kit, key), 'base64')])),
  }
  if (dom) {
    const boot = readFileSync(new URL('web-dom.js', import.meta.url),'utf8')
    return `<!doctype html><meta charset=utf-8>
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; script-src-attr 'none'; style-src 'unsafe-inline'; worker-src blob:; connect-src https:; base-uri 'none'; form-action 'none'">
<body><script type="module">
${boot}
bootDOM(${JSON.stringify(payload).replaceAll('<','\\u003c')}).catch(e=>{document.body.textContent=e.message})
</script></body>`
  }
  if (mobile.webview) return webviewDocument(resolve(mobile.webview), payload)
  const js = typeof SPARK_MOBILE_STAGED !== 'undefined' ? readFileSync(join(kit, 'runtime.js'), 'utf8') : await mobileRuntime()
  const bridge = readFileSync(new URL(web ? 'web-bridge.js' : 'bridge.js', import.meta.url), 'utf8')
  const boot = readFileSync(new URL('bootstrap.js', import.meta.url), 'utf8')
  return `<!doctype html><meta charset=utf-8>
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; worker-src blob:; connect-src https:; base-uri 'none'">
<style>html,body,.surface{width:100%;height:100%;overflow:hidden;margin:0}.surface{position:relative;touch-action:none;user-select:none}.surface>canvas{position:absolute;inset:0;width:100%;height:100%}</style>
<body><script>${bridge}</script><script type="module">
${js.replace(/<\/script/gi, '<\\/script')}
${boot}
bootMobile(${JSON.stringify(payload).replaceAll('<', '\\u003c')})
</script></body>`
}
const html = await document()
if (web) {
  mkdirSync(out, { recursive: true })
  if (!dom) copyFileSync(join(kit, 'LICENSE-Roboto.txt'), join(out, 'LICENSE-Roboto.txt'))
  writeFileSync(join(out, 'index.html'), html)
} else {
  await packageNative()
}
async function packageNative() {
  const { build } = target === 'ios' ? await import('./ios.mjs') : await import('./android.mjs')
  const assets = mkdtempSync(join(tmpdir(), 'spark-mobile-'))
  try {
    writeFileSync(join(assets, 'index.html'), html)
    if (!mobile.webview) copyFileSync(join(kit, 'LICENSE-Roboto.txt'), join(assets, 'LICENSE-Roboto.txt'))
    mkdirSync(out, { recursive: true })
    await build({ name, identifier, version, assets, out, native, mobile, device, release, upload, number: Number(number) })
    if (launch) execFileSync(process.execPath, [join(import.meta.dirname,'run-ios.mjs'),join(out,identifier+'.app')], {stdio:'inherit'})
  } finally {
    rmSync(assets, { recursive: true, force: true })
  }
}
