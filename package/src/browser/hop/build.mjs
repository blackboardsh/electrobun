import {fullSDK} from './sdk-files.js'
import { stageSparkSdk } from '../../../scripts/stage-spark-sdk.mjs'
// Stage one browser-only devkit. No native runtime downloads or publication.
import { build } from 'esbuild'
import { stageHopCatalog } from '../../../../templates/hop-catalog.mjs'
import { cpSync, mkdirSync } from 'node:fs'
import { resolve } from 'node:path'
import { builtinModules } from 'node:module'
process.chdir(import.meta.dirname)
const out = resolve(process.env.SPARK_BROWSER_OUT || '../../../dist/api/hop')
mkdirSync(out, { recursive: true })
stageHopCatalog(out)
cpSync(resolve(process.env.SPARK_UI_OUT || '../../ui-core/zig-out/browser'), out, { recursive: true })
cpSync('../../sdks/hop/starter', out + '/starter', { recursive: true })
for (const name of fullSDK)
  cpSync('../../sdks/hop/' + name, out + '/' + name)
await build({
  absWorkingDir: import.meta.dirname,
  entryPoints: {
    compiler: 'compiler-worker.js',
    guest: 'guest-worker.js',
    runtime: 'runtime.js',
  },
  bundle: true,
  // Bundled workers also run inside opaque preview frames as classic blob scripts.
  define: { 'import.meta.url': 'self.location.href' },
  format: 'esm',
  platform: 'browser',
  outdir: out,
  external: [...builtinModules, 'node:*'],
})

// Standalone, opt-in GPU UI libraries. Do not import them from the Spark guest
// or include them in the mobile/app payload by default.
const components = resolve(import.meta.dirname, '../gpu-ui/components')
await build({
  entryPoints: [...['surface','editor','tree','terminal'].map(name => components+'/'+name+'.js'), resolve(components,'../spark.js')],
  entryNames:'[name]', outdir: out+'/components', format:'esm', bundle:true, minify:true, platform:'browser',
})
for (const file of ['JetBrainsMono-Regular.ttf','LICENSE-JetBrainsMono.txt'])
  cpSync(components+'/'+file, out+'/components/'+file)
stageSparkSdk(out)
