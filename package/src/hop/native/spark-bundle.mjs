// Portable assembly of an unpacked Spark development bundle. Inputs are a
// trusted, verified release devkit and a prepared Resources tree, never source
// code evaluated by this process. Signing and installer creation are separate.
import { realpathSync, lstatSync, chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

export function bundleSpark({ devkit, resources, output, name, identifier, version, thunder = true }) {
  const { product, target } = JSON.parse(readFileSync(join(devkit, 'native-devkit.json')))
  if (product?.name !== 'electrobun' || !product.version ||
      !['macos', 'win', 'linux'].includes(target.os) || !['arm64', 'x64'].includes(target.arch))
    throw Error('Invalid Electrobun devkit')
  if (typeof name !== 'string' || !/^[\p{L}\p{N}][\p{L}\p{N} ._-]{0,79}$/u.test(name) ||
      /[. ]$/.test(name) || !/^[a-zA-Z][\w-]*(\.[a-zA-Z0-9-]+)+$/.test(identifier) ||
      typeof version !== 'string' || !/^\d+\.\d+\.\d+$/.test(version) || typeof thunder !== 'boolean')
    throw Error('Invalid Spark app metadata')
  const mac = target.os === 'macos'
  const win = target.os === 'win'
  const exe = win ? '.exe' : ''
  const ext = mac ? '.dylib' : win ? '.dll' : '.so'
  const folder = join(output, name + (mac ? '.app' : ''))
  const root = mac ? join(folder, 'Contents') : folder
  const bin = join(root, mac ? 'MacOS' : 'bin')
  const res = join(root, 'Resources')
  const files = ['launcher' + exe, (thunder ? 'hop' : 'hop-ui') + exe,
    'libNativeWrapper' + ext, (win ? '' : 'lib') + 'ElectrobunCore' + ext,
    'libasar' + ext, 'bspatch' + exe, 'zig-zstd' + exe]
  if (win) files.push('WebView2Loader.dll', 'd3dcompiler_47.dll')
  for (const file of files) if (!existsSync(join(devkit, file))) throw Error('Missing runtime file ' + file)
  if (!WebAssembly.validate(readFileSync(join(resources, 'main.wasm')))) throw Error('Invalid main.wasm')
  mkdirSync(output, { recursive: true })
  mkdirSync(folder)
  mkdirSync(bin, { recursive: true })
  cpSync(resources, res, { recursive: true, filter(path) {
    if (lstatSync(path).isSymbolicLink()) throw Error('Unexpected symlink in Spark resources')
    return true
  } })
  for (const file of files) {
    const path = join(bin, file === files[1] ? 'spark' + exe : file)
    copyFileSync(join(devkit, file), path)
    if (!win) chmodSync(path, 0o755)
  }
  const json = (file, value) => writeFileSync(join(res, file), JSON.stringify(value))
  json('version.json', { version, hash: 'dev', channel: 'dev', name, identifier, baseUrl: '', updateAuthority: 'direct' })
  json('build.json', { mainProcess: 'spark', electrobunVersion: product.version, defaultRenderer: 'native',
    availableRenderers: ['native'], buildEnvironment: 'dev', updateAuthority: 'direct', runtime: {} })
  if (mac) writeFileSync(join(root, 'Info.plist'), `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>${name}</string>
<key>CFBundleIdentifier</key><string>${identifier}</string>
<key>CFBundleShortVersionString</key><string>${version}</string>
<key>CFBundleVersion</key><string>${version}</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>launcher</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>\n`)
  return folder
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const [devkit, resources, output, config] = process.argv.slice(2)
  if (!config) throw Error('Usage: node spark-bundle.mjs <devkit> <resources> <output> <app.json>')
  console.log(bundleSpark({ ...JSON.parse(readFileSync(config)), devkit, resources, output }))
}
