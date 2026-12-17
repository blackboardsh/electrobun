// Stage the same sources and resources as the interactive Kitchen. The release
// fixture provides the freshly built Spark runner, native wrapper and core.
import { mkdir, mkdtemp, rm, readFile, writeFile, copyFile } from 'node:fs/promises'
import { join } from 'node:path'
import { execFileSync } from 'node:child_process'
import { tmpdir } from 'node:os'

const [dest, ...args] = process.argv.slice(2)
const testing = args.includes('--test')
const views = args.includes('--test-views')
const index = args.indexOf('--url')
const url = index >= 0 ? args[index + 1] : ''
if (!dest || (views && !testing) || (testing && !/^http:\/\/127\.0\.0\.1:\d+\/ping$/.test(url)) || (!testing && url))
  throw Error('Usage: node compile.mjs <Resources dir> [--test --url http://127.0.0.1:PORT/ping [--test-views]]')

const file = path => new URL(path, import.meta.url)
const sources = async (paths, prefix = '') => Object.fromEntries(
  await Promise.all(paths.map(async name => [name, await readFile(file(prefix + name), 'utf8')])),
)
const compiler = args.indexOf('--compiler')
const project = await sources(['main.ts', 'scene.ts', 'checks.ts', 'settings.ts'])
if (testing) project['settings.ts'] = 'export const testURL = ' + JSON.stringify(url) + '\nexport const testViews = ' + views

await mkdir(join(dest, 'app/assets'), { recursive: true })
await mkdir(join(dest, 'app/views/mainview'), { recursive: true })
for (const name of ['icon.png', 'icon.ico', 'view.html', 'style.css'])
  await copyFile(file(name), join(dest, name))
await copyFile(file('assets/sentinel.txt'), join(dest, 'app/assets/sentinel.txt'))
await copyFile(file('pages/about.html'), join(dest, 'app/views/mainview/about.html'))
const output = join(dest, 'main.wasm')
if (compiler !== -1) {
  const dir = await mkdtemp(join(tmpdir(), 'spark-kitchen-'))
  try {
    for (const [name, body] of Object.entries(project))
      await writeFile(join(dir, name), body)
    execFileSync(process.execPath, [args[compiler + 1], join(dir, 'main.ts'), output], { stdio: 'inherit' })
  } finally {
    await rm(dir, { recursive: true, force: true })
  }
} else {
  const { compile } = await import('../../../package/src/browser/hop/compiler.js')
  const sdk = await sources(['index.ts', 'thunder.ts', 'thumper.ts'], '../../../package/src/sdks/hop/')
  const bytes = await compile(project, sdk, undefined, { native: true, optimize: true })
  await writeFile(output, bytes)
}
