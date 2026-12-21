// Make a local, relocatable SDK. Only build machines need the compiler.
import { createRequire } from 'node:module'
import { mobileRuntime } from './runtime.mjs'
import { writeFileSync, cpSync, mkdirSync, mkdtempSync, renameSync, rmSync, existsSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
const require = createRequire(new URL('../browser/hop/package.json', import.meta.url))
const { build } = require('esbuild')
const root = import.meta.dirname
const kit = resolve(process.env.SPARK_BROWSER_OUT || join(root, '../../dist/api/hop'))
const out = resolve(process.argv[2] || join(root, '../../dist/mobile'))
if (existsSync(out)) throw Error('Choose a new output directory for the mobile SDK')
mkdirSync(dirname(out), { recursive: true })
const dir = mkdtempSync(out + '-')
try {
  await build({
    entryPoints: [join(root, 'build.mjs')],
    outfile: join(dir, 'build.mjs'),
    bundle: true, platform: 'node', format: 'esm', minify: true,
    external: ['./android.mjs', './ios.mjs', './webview.mjs'],
    define: { SPARK_MOBILE_STAGED: 'true' },
  })
  for (const file of ['native/build.mjs','native/mobile.h','native/jni.c','bridge.js','web-bridge.js','web-dom.js','web.zig','webview.mjs','run-ios.mjs','ios-project.mjs','bootstrap.js','android.mjs','ios.mjs','android/MainActivity.java','ios/AppDelegate.m'])
    cpSync(join(root, file), join(dir, file))
  for (const file of ['guest.js','ui.wasm','ui.wgsl','Roboto-Subset.ttf','LICENSE-Roboto.txt','index.ts','thumper.ts','thunder.ts'])
    cpSync(join(kit, file), join(dir, 'kit', file))
  writeFileSync(join(dir,'kit/runtime.js'), await mobileRuntime())
  renameSync(dir, out)
  console.log('Mobile SDK ready in ' + out)
} finally {
  rmSync(dir, { recursive: true, force: true })
}
