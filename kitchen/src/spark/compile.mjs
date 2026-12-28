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
// Only the explicitly opted-in desktop CI fixture may replace the clipboard.
const disposableClipboard = testing && compiler !== -1 && process.env.CI === 'true' &&
  process.env.ELECTROBUN_TEST_DISPOSABLE_CLIPBOARD === '1'
const project = await sources(['main.ts', 'scene.ts', 'checks.ts', 'settings.ts'])
if (testing) project['settings.ts'] = [
  'export const testURL = ' + JSON.stringify(url),
  'export const testViews = ' + views,
  'export const disposableClipboard = ' + disposableClipboard,
].join('\n')

await mkdir(join(dest, 'app/assets'), { recursive: true })
if (disposableClipboard) {
  const png = '89504e470d0a1a0a0000000d4948445200000002000000010806000000f4227f8a0000000e49444154789c63f8cfc00042ff010ff903fd851199760000000049454e44ae426082'
  await writeFile(join(dest, 'app/assets/red-blue.png'), Buffer.from(png, 'hex'))
}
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
