// Stage one browser-only devkit. No native runtime downloads or publication.
import { build } from 'esbuild'
import { cpSync, mkdirSync } from 'node:fs'
import { resolve } from 'node:path'
import { builtinModules } from 'node:module'
process.chdir(import.meta.dirname)
const out = resolve('../../../dist/api/hop')
mkdirSync(out, { recursive: true })
cpSync('../../ui-core/zig-out/browser', out, { recursive: true })
cpSync('../../sdks/hop/starter', out + '/starter', { recursive: true })
cpSync('../../sdks/hop/index.ts', out + '/sdk.ts')
await build({
  entryPoints: {
    compiler: 'compiler-worker.js',
    guest: 'guest-worker.js',
    runtime: 'runtime.js',
  },
  bundle: true,
  format: 'esm',
  platform: 'browser',
  outdir: out,
  external: [...builtinModules, 'node:*'],
})
