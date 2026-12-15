import { readFile, writeFile } from 'node:fs/promises'
import { compile } from '../../browser/hop/compiler.js'

const read = name => readFile(new URL('../../sdks/hop/' + name, import.meta.url), 'utf8')
const files = async (names, prefix = '') => Object.fromEntries(
  await Promise.all(names.map(async name => [name, await read(prefix + name)])),
)
const sdk = await files(['index.ts', 'thumper.ts', 'thunder.ts'])
const sources = await files(['main.ts', 'cube.ts'], 'starter/')
await writeFile(process.argv[2], await compile(sources, sdk))
