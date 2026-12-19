// Bundle the mobile UI hooks from this SDK checkout. UI core, guest and font
// remain prebuilt artifacts. No Zig installation is needed here.
import { createRequire } from 'node:module'
import { builtinModules } from 'node:module'

export async function mobileRuntime() {
  const require = createRequire(new URL('../browser/hop/package.json', import.meta.url))
  const { build } = require('esbuild')
  const result = await build({
    absWorkingDir: import.meta.dirname,
    entryPoints: ['../browser/hop/runtime.js'],
    bundle: true,
    write: false,
    format: 'esm',
    platform: 'browser',
    external: [...builtinModules, 'node:*'],
  })
  return result.outputFiles[0].text
}
