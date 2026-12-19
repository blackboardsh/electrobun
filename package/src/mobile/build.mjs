// Development mobile targets share the browser Spark ABI. Compile only project
// sources and copy the resulting Wasm and the runtime, never the compiler.
import { copyFileSync, readFileSync, realpathSync, writeFileSync, mkdtempSync, rmSync, mkdirSync } from 'node:fs'
import { join, resolve, dirname, sep } from 'node:path'
import { tmpdir } from 'node:os'
import { compile } from '../browser/hop/compiler.js'

const [, , target, entry, view, out, name, identifier, version] = process.argv
if (target !== 'android' && target !== 'ios') throw Error('Expected android or ios')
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
const sdk = Object.fromEntries(['index.ts','thumper.ts','thunder.ts'].map(key => [key, readFileSync(join(kit, key), 'utf8')]))
const wasm = await compile(readFileSync(entry, 'utf8'), sdk, source, { optimize: true })
const module = await WebAssembly.compile(wasm)
if (!WebAssembly.Module.exports(module).some(x => x.kind === 'function' && x.name === 'start'))
  throw Error('Export function start(): void from the Spark entrypoint')
const payload = {
  wasm: Buffer.from(wasm).toString('base64'),
  files: { 'view.html': readFileSync(view, 'utf8'), 'style.css': readFileSync(join(root, 'style.css'), 'utf8') },
  assets: Object.fromEntries(['guest.js', 'ui.wasm', 'ui.wgsl', 'Roboto-Subset.ttf'].map(key => [key, readFileSync(join(kit, key), 'base64')])),
}
const js = readFileSync(join(kit, 'runtime.js'), 'utf8')
const boot = readFileSync(new URL('bootstrap.js', import.meta.url), 'utf8')
const html = `<!doctype html><meta charset=utf-8>
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; worker-src blob:; base-uri 'none'">
<style>html,body,.surface{width:100%;height:100%;overflow:hidden;margin:0}.surface{position:relative;touch-action:none;user-select:none}.surface>canvas{position:absolute;inset:0;width:100%;height:100%}</style>
<body><script type="module">
${js.replace(/<\/script/gi, '<\\/script')}
${boot}
bootMobile(${JSON.stringify(payload).replaceAll('<', '\\u003c')})
</script></body>`
const { build } = await import('./' + target + '.mjs')
const assets = mkdtempSync(join(tmpdir(), 'spark-mobile-'))
try {
  writeFileSync(join(assets, 'index.html'), html)
  copyFileSync(join(kit, 'LICENSE-Roboto.txt'), join(assets, 'LICENSE-Roboto.txt'))
  mkdirSync(out, { recursive: true })
  await build({ name, identifier, version, assets, out })
} finally {
  rmSync(assets, { recursive: true, force: true })
}
