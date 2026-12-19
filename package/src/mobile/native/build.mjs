// Compile the application's main process as a native library. Both hosts
// dispatch lifecycle and WebView messages through the ABI in mobile.h.
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync } from 'node:fs'
import { join, resolve } from 'node:path'

const run = (tool, args) => execFileSync(tool, args, { stdio: 'inherit' })

function rustc() {
  if (process.env.RUSTC) return process.env.RUSTC
  // Homebrew rustc can shadow the rustup toolchain with the mobile targets.
  try { return execFileSync('rustup', ['which', 'rustc'], { encoding: 'utf8', stdio:['ignore','pipe','ignore'] }).trim() }
  catch { return 'rustc' }
}

function compile({ language, entry }, library, zigTarget, rustTarget) {
  if (language === 'zig') {
    run(process.env.ZIG || 'zig', [
      'build-lib', resolve(entry), '-static', '-fPIC', '-O', 'ReleaseSmall', '-target', zigTarget,
      '-femit-bin=' + library,
    ])
  } else if (language === 'rust') {
    run(rustc(), [
      '--edition=2024', '--crate-name', 'electrobun_app', '--crate-type=staticlib',
      '--target', rustTarget, '-Cpanic=abort', '-Copt-level=s', '-Crelocation-model=pic',
      resolve(entry), '-o', library,
    ])
  } else throw Error('Expected Zig or Rust as the mobile main process')
}

export function buildIOS(native, outDir, { cpu, simulator }) {
  if (cpu !== 'arm64' && !(simulator && cpu === 'x86_64')) throw Error('Invalid mobile Apple target')
  const arch = cpu === 'arm64' ? 'aarch64' : cpu
  mkdirSync(outDir, { recursive: true })
  const archive = resolve(outDir, 'libApp.a')
  compile(native, archive, arch + '-ios.15.0' + (simulator ? '-simulator' : ''),
    arch + '-apple-ios' + (simulator && arch === 'aarch64' ? '-sim' : ''))
  return archive
}

const abis = {
  'arm64-v8a': 'aarch64',
  x86_64: 'x86_64',
}

function ndkRoot() {
  const explicit = process.env.ANDROID_NDK_HOME || process.env.ANDROID_NDK_ROOT
  if (explicit) return explicit
  const directory = join(process.env.ANDROID_HOME || process.env.ANDROID_SDK_ROOT || '', 'ndk')
  const latest = existsSync(directory) && readdirSync(directory)
    .filter(x => /^\d+\.\d+\.\d+$/.test(x)).sort((a,b) => a.localeCompare(b, 'en', {numeric:true})).pop()
  if (!latest) throw Error('Install the Android NDK or set ANDROID_NDK_HOME')
  return join(directory, latest)
}

export function buildAndroid(native, outDir) {
  const host = process.platform === 'darwin' ? 'darwin-x86_64' : 'linux-x86_64'
  const tools = resolve(ndkRoot(), 'toolchains/llvm/prebuilt', host, 'bin')
  mkdirSync(outDir, { recursive: true })
  const scratch = mkdtempSync(join(outDir, 'native-'))
  try {
    return Object.entries(abis).map(([abi, arch]) => {
      const so = 'lib/' + abi + '/libelectrobun_mobile.so'
      const archive = resolve(scratch, abi + '.a')
      mkdirSync(join(outDir, 'lib', abi), { recursive: true })
      compile(native, archive, arch + '-linux-android', arch + '-linux-android')
      run(join(tools, arch + '-linux-android26-clang'), [
        '-shared', '-fPIC', '-Os', '-Wl,--gc-sections,--exclude-libs,ALL,-z,defs,-z,max-page-size=16384',
        '-Wl,-soname,libelectrobun_mobile.so', '-s', join(import.meta.dirname, 'jni.c'), archive,
        '-ldl', '-llog', '-lunwind', '-lm', '-o', resolve(outDir, so),
      ])
      return so
    })
  } finally { rmSync(scratch, {recursive:true, force:true}) }
}
