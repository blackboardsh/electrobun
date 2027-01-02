// Portable assembly of an unpacked Spark development bundle. Inputs are a
// trusted, verified release devkit and a prepared Resources tree, never source
// code evaluated by this process. Signing and installer creation are separate.
import { realpathSync, lstatSync, chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { canUseUIRunner, fullRuntimeReason } from './spark-treeshake.mjs'
import { execFileSync } from 'node:child_process'
import { join, relative, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

export function bundleSpark({ devkit, resources, output, name, identifier, version, thunder = true, optimize = 'releaseSmall',
  treeshake = false, managedUpdateControls = false, insightsEnabled = false }) {
  const { product, target } = JSON.parse(readFileSync(join(devkit, 'native-devkit.json')))
  if (product?.name !== 'electrobun' || !product.version ||
      !['macos', 'win', 'linux'].includes(target.os) || !['arm64', 'x64'].includes(target.arch))
    throw Error('Invalid Electrobun devkit')
  if (typeof name !== 'string' || !/^[\p{L}\p{N}][\p{L}\p{N} ._-]{0,79}$/u.test(name) ||
      /[. ]$/.test(name) || !/^[a-zA-Z][\w-]*(\.[a-zA-Z0-9-]+)+$/.test(identifier) ||
      typeof version !== 'string' || !/^\d+\.\d+\.\d+$/.test(version) || typeof thunder !== 'boolean' || typeof treeshake !== 'boolean')
    throw Error('Invalid Spark app metadata')
  if (optimize !== 'releaseSmall' && optimize !== 'releaseFast') throw Error('Invalid Spark optimization')
  const fast = optimize === 'releaseFast'
  const mac = target.os === 'macos'
  const win = target.os === 'win'
  const exe = win ? '.exe' : ''
  const ext = mac ? '.dylib' : win ? '.dll' : '.so'
  const folder = join(output, name + (mac ? '.app' : ''))
  const root = mac ? join(folder, 'Contents') : folder
  const bin = join(root, mac ? 'MacOS' : 'bin')
  const res = join(root, 'Resources')
  const wasm = resolve(resources, 'main.wasm')
  if (!lstatSync(wasm).isFile()) throw Error('Invalid main.wasm')
  const bytes = readFileSync(wasm)
  if (!WebAssembly.validate(bytes)) throw Error('Invalid main.wasm')
  const suffix = (fast ? '-fast' : '') + exe
  const runner = 'spark-compact' + suffix
  let profile
  if (treeshake && thunder) {
    const module = new WebAssembly.Module(bytes)
    const ui = canUseUIRunner(module, resources)
    const reason = ui ? (existsSync(join(devkit, 'hop-ui' + suffix)) ? null : 'no UI runner in target devkit')
      : managedUpdateControls || insightsEnabled ? 'managed services'
      : !existsSync(join(devkit, runner)) ? 'no compact runtime in target devkit'
      : fullRuntimeReason(module, resources)
    if (reason) console.error('Spark treeshake using the full runtime (' + reason + ')')
    else profile = ui ? 'ui' : 'scene'
  }
  const compact = profile === 'scene'
  const files = compact ? ['launcher' + exe, runner] : [
    'launcher' + exe, (thunder && profile !== 'ui' ? 'hop' : 'hop-ui') + suffix,
    'libNativeWrapper' + ext, (win ? '' : 'lib') + 'ElectrobunCore' + ext,
    'libasar' + ext]
  // Portable bundles always target the dev channel. Leave build tools in the kit.
  if (!treeshake) files.push('bspatch' + exe, 'zig-zstd' + exe)
  if (win && !compact) files.push('WebView2Loader.dll', 'd3dcompiler_47.dll')
  for (const file of files) if (!existsSync(join(devkit, file))) throw Error('Missing runtime file ' + file)
  mkdirSync(output, { recursive: true })
  mkdirSync(folder)
  mkdirSync(bin, { recursive: true })
  cpSync(resources, res, { recursive: true, filter(path) {
    if (lstatSync(path).isSymbolicLink()) throw Error('Unexpected symlink in Spark resources')
    // Only omit the input guest. Webviews can have their own WASM assets.
    return !fast || relative(resources, path).toLowerCase() !== 'main.wasm'
  } })
  if (fast) {
    const guest = resolve(bin, 'spark-guest' + ext)
    // Only compiler code from the verified devkit runs on the build host.
    // The guest and target runner are executed on the destination machine.
    execFileSync(process.execPath, [
      resolve(devkit, 'spark-aot/compile.mjs'), '--wasm', wasm,
      '--target', (win ? 'windows' : target.os) + '-' + target.arch, '--out', guest,
      ...(process.env.ZIG ? ['--zig', process.env.ZIG] : []),
    ], { stdio: ['ignore', 2, 2] })
    const result = lstatSync(guest)
    if (!result.isFile() || !result.size) throw Error('Missing compiled Spark guest')
  }
  for (const file of files) {
    const path = join(bin, file === files[1] ? 'spark' + exe : file)
    copyFileSync(join(devkit, file), path)
    if (!win) chmodSync(path, 0o755)
  }
  const json = (file, value) => writeFileSync(join(res, file), JSON.stringify(value))
  json('version.json', { version, hash: 'dev', channel: 'dev', name, identifier, baseUrl: '', updateAuthority: 'direct' })
  json('build.json', { mainProcess: 'spark', ...(profile ? { sparkProfile: profile } : {}), electrobunVersion: product.version, defaultRenderer: 'native',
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
