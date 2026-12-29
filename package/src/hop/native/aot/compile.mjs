// Build a native guest library. Only run on trusted project input.
// The selected compiler runs on the build host; Zig targets the requested OS.
import { createHash, randomUUID } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { dirname, isAbsolute, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { parseArgs } from 'node:util'

const here = dirname(fileURLToPath(import.meta.url))
const version = '1.0.42'
// Digests from https://github.com/WebAssembly/wabt/releases/tag/1.0.42
const pins = {
  'macos-arm64': '3f654779b436c628db3ca4323c51538815f5fbc887a6d5f3bb1c18d36281e240',
  'linux-arm64': 'a7632c1cc66f70886441842ecf5a2ffa91a98c79e026059458451234ad013ea8',
  'linux-x64': '84895407a6bbb80e918f33b16b2fb2206021c150b6bc9ff6f761263a745ab131',
  'windows-x64': '62f1eb2b51aa57cf0f0b8ba333bf2c72a049930aa9c5de01dcad271c4fe48c88',
  wasi: '72dd192ae9334d790fa893fb92d3339e2135f74e111228af2646148a1f694ca7',
}
const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const host = process.platform === 'darwin' ? 'macos-arm64'
  : process.platform === 'win32' ? 'windows-x64' : 'linux-' + process.arch
const run = (cwd, program, args) => execFileSync(program, args, { cwd, windowsHide: true, stdio: 'inherit' })

async function archive(kind, local) {
  if (!pins[kind]) throw Error('No Spark AOT compiler for ' + kind)
  const name = 'wabt-' + version + '-' + kind + '.tar.gz'
  const cache = process.env.SPARK_AOT_CACHE || join(homedir(), '.cache', 'electrobun', 'spark-aot')
  const path = local ? resolve(local) : join(cache, name)
  const verify = bytes => {
    if (digest(bytes) !== pins[kind]) throw Error('Invalid SHA-256 for ' + name + ' at ' + path)
    return bytes
  }
  if (local || existsSync(path)) return verify(readFileSync(path))
  if (/^(1|yes|on|true)$/i.test(process.env.DASH_RELEASE_OFFLINE || ''))
    throw Error('Offline Spark AOT needs a cached ' + path)
  const url = 'https://github.com/WebAssembly/wabt/releases/download/' + version + '/' + name
  const res = await fetch(url, { signal: AbortSignal.timeout(120000) })
  if (!res.ok) throw Error('Downloading ' + name + ' failed with HTTP ' + res.status)
  const bytes = verify(Buffer.from(await res.arrayBuffer()))
  mkdirSync(cache, { recursive: true, mode: 0o700 })
  const pending = path + '.' + randomUUID()
  try {
    writeFileSync(pending, bytes, { flag: 'wx', mode: 0o600 })
    renameSync(pending, path)
  } finally {
    rmSync(pending, { force: true })
  }
  return bytes
}

async function translate(dir, local) {
  const root = 'wabt-' + version + '/'
  const tool = 'bin/wasm2c' + (process.platform === 'win32' ? '.exe' : '')
  // Extract the exact bytes checked above, never an executable from PATH.
  mkdirSync(join(dir, 'wabt'))
  const unpack = (bytes, paths) => {
    writeFileSync(join(dir, 'release.tar.gz'), bytes)
    run(dir, 'tar', ['-xzf', 'release.tar.gz', '-C', 'wabt', '--strip-components=1', ...paths.map(p => root + p)])
  }
  unpack(await archive(host, local), [tool, 'include/wasm-rt.h', 'include/wasm-rt-exceptions.h', 'share/wabt/wasm2c'])
  const args = ['guest.wasm', '--no-debug-names', '--module-name=spark', '-o', 'app.c']
  // WABT publishes no Intel Mac binary. Its Windows build also depends on
  // x64 libcrypto, which may be absent on a clean machine.
  if (!process.env.SPARK_WABT_WASI_ARCHIVE && !(process.platform === 'darwin' && process.arch === 'x64')) {
    try {
      run(dir, join(dir, 'wabt', tool), args)
      return
    } catch (error) {
      // Don't retry a rejected guest under a different translator.
      if (error.status !== 127 && (error.status >>> 0) !== 0xc0000135 &&
          error.signal !== 'SIGABRT' && error.code !== 'ENOENT') throw error
    }
  }
  unpack(await archive('wasi', process.env.SPARK_WABT_WASI_ARCHIVE), ['bin/wasm2c'])
  const { WASI } = await import('node:wasi')
  const wasi = new WASI({ version: 'preview1', args: ['wasm2c', ...args], preopens: { '.': dir }, returnOnExit: true })
  const mod = wasiCompiler(readFileSync(join(dir, 'wabt/bin/wasm2c')))
  const result = wasi.start(new WebAssembly.Instance(mod, { wasi_snapshot_preview1: wasi.wasiImport }))
  if (result) throw Error('WASI wasm2c failed with exit code ' + result)
}

// The 1.0.42 WASI translator was linked with a 64 KiB stack. Its own
// recursive C writer overflows on large functions in Dash. Reserve four
// extra pages *in the build tool only*, never in the app being compiled.
// Both hashes guard this layout. For a new WABT release recheck its stack
// size before updating the pins. Prefer an upstream build with a larger stack.
function wasiCompiler(bytes) {
  if (digest(bytes) !== '441673cf144c799a12c2d59a56e520a9859276e937471507e35fcade8b7a6800')
    throw Error('Unexpected WASI wasm2c layout')
  // wasm-objdump -x/-d shows a 12-page memory, __stack_pointer and
  // __heap_base at 778672, __heap_end at 786432. Their signed LEB immediates
  // have room for 4 * 65536 by adding 16 to the third payload byte.
  bytes[0xb28] += 4 // memory.minimum
  bytes[0xb31] += 16 // __stack_pointer
  for (const at of [0xb2502, 0xb251a, // __heap_end
    0xb2508, 0xb2521, 0xb2541, 0xb2550, 0xb2602, 0xb260a, 0xb2616, 0xb2665]) // __heap_base
    bytes[at + 3] += 16
  if (digest(bytes) !== '7eb5f48aed26abf288c258bd619305badf7a6f3989941c3d3b29865da8f63e5e')
    throw Error('WASI wasm2c stack adjustment failed')
  return new WebAssembly.Module(bytes)
}

// Match the interpreter's per-instance cap even when Wasm omitted its max.
// Fail closed on changes to the pinned translator's declaration format.
export function boundMemory(source, component) {
  const limit = component ? 4096 : 256
  const allocation = /wasm_rt_allocate_memory\(&instance->w2c_memory, (\d+), (\d+), 0, 65536\);/g
  const memory = [...source.matchAll(allocation)]
  if (memory.length !== 1 || +(memory[0][1]) > limit ||
      source.split('wasm_rt_allocate_memory(').length !== 2)
    throw Error('Spark requires a single exported memory within ' + limit + ' pages')
  const tables = [...source.matchAll(/wasm_rt_allocate_funcref_table\(&instance->w2c_T0, (\d+), (\d+)\);/g)]
  if (tables.length > 1 || (tables.length && +tables[0][2] > 10000000) ||
      source.split('wasm_rt_allocate_funcref_table(').length !== tables.length + 1 ||
      source.includes('wasm_rt_allocate_externref_table('))
    throw Error('Unsupported Spark function table')
  return source.replace(allocation, (_, initial, maximum) =>
    'wasm_rt_allocate_memory(&instance->w2c_memory, ' + initial + ', ' + Math.min(limit, maximum) + ', 0, 65536);')
}

// Zig 0.17 bundles the Darwin headers but only adds them to the include
// search path automatically for macOS. The archive uses libc, no frameworks.
function darwinHeaders(zig) {
  const env = execFileSync(zig, ['env'], { encoding: 'utf8', windowsHide: true })
  const lib = env.match(/^\s*\.lib_dir = ("(?:[^"\\]|\\.)*"),/m)
  if (!lib) throw Error('Cannot locate the Zig Darwin headers for iOS')
  return join(JSON.parse(lib[1]), 'libc/include/any-darwin-any')
}

export function iosDeploymentTarget() {
  const minimum = process.env.IPHONEOS_DEPLOYMENT_TARGET || '16.0'
  if (!/^\d+(?:\.\d+){0,2}$/.test(minimum)) throw Error('Invalid IPHONEOS_DEPLOYMENT_TARGET')
  // Zig needs at least the major and minor components.
  return minimum.includes('.') ? minimum : minimum + '.0'
}

export async function compile({ wasm, out, target, component = false, static: staticLink = false, zig = process.env.ZIG_BINARY || process.env.ZIG || 'zig', wabt = process.env.SPARK_WABT_ARCHIVE }) {
  const ios = target === 'ios-arm64' || target === 'ios-simulator-arm64' || target === 'maccatalyst-arm64'
  if (!wasm || !out || (!ios && !/^(macos|linux|windows)-(arm64|x64)$/.test(target)))
    throw Error('Usage: compile.mjs --wasm FILE --out LIB --target <macos|linux|windows>-<arm64|x64> or <ios|ios-simulator|maccatalyst>-arm64 [--zig PATH] [--wabt ARCHIVE] [--component] [--static]')
  if (resolve(wasm) === resolve(out)) throw Error('Spark output would overwrite the input Wasm')
  const staticGuest = ios || staticLink
  const [os, arch] = target.split('-')
  if (staticGuest && (!component || (!ios && os !== 'macos')))
    throw Error('Static Spark guests require --component and an iOS, Mac Catalyst or macOS target')
  const triple = ios ? 'aarch64-' + os + '.' + iosDeploymentTarget() + (target === 'ios-simulator-arm64' ? '-simulator' : '')
    : (arch === 'arm64' ? 'aarch64-' : 'x86_64-') +
      ({ macos: 'macos.12.0', linux: 'linux-gnu.2.28', windows: 'windows-gnu' })[os]
  const file = staticGuest ? 'guest.a' : 'guest' + ({ macos: '.dylib', linux: '.so', windows: '.dll' })[os]
  const bytes = readFileSync(wasm)
  if (!WebAssembly.validate(bytes)) throw Error('Invalid Spark guest Wasm')
  const dir = mkdtempSync(join(tmpdir(), 'spark-aot-'))
  try {
    writeFileSync(join(dir, 'guest.wasm'), bytes)
    await translate(dir, wabt)
    const app = join(dir, 'app.c')
    writeFileSync(app, boundMemory(readFileSync(app, 'utf8'), component))
    run(dir, process.execPath, [join(here, 'gen-bridge.mjs'), ...(component ? ['--component'] : [])])
    copyFileSync(join(here, 'bridge.c'), join(dir, 'bridge.c'))
    writeFileSync(join(dir, 'identity.c'), '#ifdef _WIN32\n__declspec(dllexport)\n#else\n__attribute__((visibility("default")))\n#endif\n' +
      'const char* spark_aot_v1_identity(void) { return "spark-guest-sha256:' + digest(bytes) + '"; }\n')
    const rt = 'wabt/share/wabt/wasm2c'
    const compiler = isAbsolute(zig) || !/[\\/]/.test(zig) ? zig : resolve(zig)
    const flags = [
      '-std=gnu11', '-fvisibility=hidden',
      '-ffp-contract=off', '-fno-strict-aliasing', '-DWASM_RT_USE_SEGUE=0',
      '-DWASM_RT_STACK_DEPTH_COUNT=1', '-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1',
      '-DWASM_RT_USE_MMAP=0', '-DWASM_RT_SKIP_SIGNAL_RECOVERY=1',
      '-Iwabt/include', '-I' + rt,
    ]
    const sources = ['app.c', 'bridge.c', 'identity.c',
      rt + '/wasm-rt-impl.c', rt + '/wasm-rt-mem-impl.c', rt + '/wasm-rt-exceptions-impl.c']
    if (staticGuest) {
      run(dir, compiler, [
        'build-lib', '-target', triple, '-lc', '-O', 'ReleaseFast', '-fstrip', '-femit-bin=' + file,
        ...(ios ? ['-isystem', darwinHeaders(compiler)] : []),
        '-cflags', ...flags, '--', ...sources,
      ])
    } else {
      run(dir, compiler, [
        'cc', '-target', triple, '-shared', '-s', '-O2',
        // Zig strips debug information with -s but Mach-O still retains
        // local compiler symbols unless the linker also discards locals.
        ...(os === 'macos' ? ['-Wl,-x'] : []),
        ...flags, ...sources, '-o', file,
      ])
    }
    mkdirSync(dirname(out), { recursive: true })
    copyFileSync(join(dir, file), out)
  } finally {
    rmSync(dir, { recursive: true, force: true, maxRetries: 3 })
  }
}
if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
  const { values } = parseArgs({ options: {
    wasm: { type: 'string' }, target: { type: 'string' }, out: { type: 'string' },
    zig: { type: 'string' }, wabt: { type: 'string' }, component: { type: 'boolean' }, static: { type: 'boolean' },
  } })
  await compile(values)
}
