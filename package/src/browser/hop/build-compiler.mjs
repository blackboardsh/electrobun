import {fullSDK} from './sdk-files.js'
import { build } from 'esbuild'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
const sdk = Object.fromEntries(fullSDK.map(name => [
  name, readFileSync(new URL('../../sdks/hop/' + name, import.meta.url), 'utf8'),
]))
await build({
  absWorkingDir: import.meta.dirname,
  entryPoints: ['compiler-cli.mjs'],
  outfile: resolve(process.argv[2] ?? 'hop-compiler.mjs'),
  bundle: true, format: 'esm', platform: 'node', minify: true,
  define: { HOP_SDK: JSON.stringify(sdk) },
})
