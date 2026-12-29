// Run against a same-host devkit with Node 24. Linux needs a display (xvfb-run -a).
// node package/scripts/test-bun-aot.mjs package/dist [--hutch PATH] [--timeout-ms N]
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'
import { systemTarBinary } from './windows-tar.mjs'
import { selectHutchBinary } from './hutch-launcher.mjs'
import { cleanup, exe, json, mac, pkg, probe, source, target } from './packaged-sidecars/common.mjs'
import { nativeSdkEnvironment, runNativeSdkCommand } from './test-native-sdk-architecture.mjs'
import { verifyArchitectureDevkit } from './verify-architecture-devkit.mjs'
import { parseHutchPragma, resolvePinnedHutchExecutable } from './verify-release-toolchain.mjs'

const args = ['--version', '', 'two words', '雪', 'a"b', 'C:\\back slash\\', '--', '--automation']

function project(dir, version, token, contents) {
  // Omit mainProcess to exercise the default Bun path.
  const config = {
    app: { name: 'BunProbe', identifier: 'org.electrobun.aot.' + token, version: '0.0.1' },
    release: { generatePatch: false },
    build: {
      bun: { entrypoint: 'worker.ts', aot: true },
      copy: { 'input.txt': 'staged.txt' },
      mac: { icons: null, bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false },
    },
    scripts: { postBuild: 'post.mjs' },
  }
  for (const icon of ['icon.png', 'icon.ico']) copyFileSync(join(source, 'sdks/hop/starter', icon), join(dir, icon))
  writeFileSync(join(dir, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
  writeFileSync(join(dir, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version } }))
  writeFileSync(join(dir, 'input.txt'), 'asset 雪 ' + token)
  writeFileSync(join(dir, 'post.mjs'), `
    import { appendFileSync } from 'node:fs'
    import { join } from 'node:path'
    const entry = join(process.env.ELECTROBUN_BUILD_DIR, ${JSON.stringify(contents)}, 'Resources/app/bun/index.js')
    appendFileSync(entry, '\\n;globalThis.postBuildProbe = "${token}";\\n')
  `)
  writeFileSync(join(dir, 'worker.ts'), `
    import { app, PATHS, Utils } from 'electrobun/main'
    import { readFileSync, writeFileSync } from 'node:fs'
    import { join } from 'node:path'
    setImmediate(() => {
      const result = {
        standalone: Bun.isStandaloneExecutable, mainThread: Bun.isMainThread,
        executable: process.execPath, version: Bun.version, mode: process.env.NODE_ENV,
        args: process.argv.slice(2), bunArgs: Bun.argv.slice(2),
        hook: globalThis.postBuildProbe, asset: readFileSync(join(PATHS.RESOURCES_FOLDER, 'app', 'staged.txt'), 'utf8'),
        windows: Utils.listWindowIds(),
      }
      app.on('before-quit', () => writeFileSync(process.env.PROBE_REPORT, JSON.stringify(result)))
      Utils.quit()
    })
  `)
}

function pinnedHutch() {
  const pins = parseHutchPragma(readFileSync(join(pkg, 'hutch.config.ts'), 'utf8'))
  return resolvePinnedHutchExecutable(pins.hutch, (command, args) =>
    probe(command === 'hutch' ? selectHutchBinary() : command, args))
}

const { values, positionals } = parseArgs({ allowPositionals: true,
  options: { hutch: { type: 'string' }, 'timeout-ms': { type: 'string' } } })
assert.equal(positionals.length, 1, 'Expected the native devkit directory')
const timeout = values['timeout-ms'] === undefined ? undefined : Number(values['timeout-ms'])
if (timeout !== undefined) assert.ok(Number.isInteger(timeout) && timeout > 0 && timeout <= 2 ** 31 - 1, 'Invalid --timeout-ms')
const { root, manifest, version } = verifyArchitectureDevkit(positionals[0], target)
const hutch = values.hutch ? resolve(values.hutch) : pinnedHutch()

async function exercise(channel) {
  const bundle = mac ? 'BunProbe-canary.app' : 'BunProbe-' + channel
  const contents = mac ? join(bundle, 'Contents') : bundle
  const temp = mkdtempSync(join(tmpdir(), 'Bun AOT 雪 '))
  const log = join(temp, 'probe.log')
  const report = join(temp, 'result.json')
  const token = randomUUID()

  async function run(command, args, cwd, env, timeoutMs) {
    const { signal, exitCode, output } = await runNativeSdkCommand(command, args, { cwd, env, log, timeoutMs })
    assert.equal(signal, null, command + ' terminated by signal')
    assert.equal(exitCode, 0, command + ' failed')
    assert.doesNotMatch(output, /\[waitForShutdownComplete\] Timed out/)
  }

  try {
    const dir = join(temp, 'project')
    mkdirSync(dir)
    project(dir, version, token, contents)
    const env = nativeSdkEnvironment(process.env, root)
    env.HUTCH_ELECTROBUN_TARGET_ARCH = process.arch
    env.HUTCH_BINARY = hutch
    if (mac) env.ELECTROBUN_DEVELOPER_ID = '-'
    await run(hutch, ['electrobun', 'build', '--env=' + channel], dir, env, timeout ?? 300_000)

    // Launch only the relocated bundle. The SDK projection, hooks and original assets are gone.
    const { os, arch } = manifest.target
    if (mac || channel === 'dev') {
      renameSync(join(dir, 'build', channel + '-' + os + '-' + arch, bundle), join(temp, bundle))
    } else {
      // Exercise the actual update archive. Older Windows tar builds lose Unicode
      // in argv, so pass the parent directory through cwd on extraction too.
      const artifacts = join(dir, 'artifacts')
      const archives = readdirSync(artifacts).filter(name => name.endsWith('.tar.zst'))
      assert.equal(archives.length, 1)
      const zstd = join(root, manifest.layout.runtime.zigZstd)
      await run(zstd, ['decompress', '-i', join(artifacts, archives[0]), '-o', 'inner.tar', '--no-timing'],
        dir, env, timeout ?? 30_000)
      await run(systemTarBinary(), ['-xf', 'inner.tar', '-C', '..'], dir, env, timeout ?? 30_000)
    }
    await cleanup(dir)
    const resources = join(temp, contents, 'Resources')
    const bin = join(temp, contents, mac ? 'MacOS' : 'bin')
    if (mac) {
      execFileSync('codesign', ['--verify', '--strict', '--deep', join(temp, bundle)])
      execFileSync('codesign', ['--verify', '--strict', join(bin, 'bun')])
    }
    const metadata = json(join(resources, 'build.json'))
    const bun = manifest.toolchains.bun.defaultVersion
    assert.equal(metadata.bunAotVersion, 1)
    assert.equal(metadata.mainProcess, 'bun')
    assert.equal(metadata.electrobunVersion, version)
    assert.equal(metadata.runtimeVersions.bun, bun)
    for (const file of ['main.js', 'app/bun/index.js']) assert.ok(!existsSync(join(resources, file)), 'Unexpected ' + file)
    // A direct NODE_ENV read is baked in by the compiler, even when the
    // launching process supplies a different runtime value.
    const launchEnv = { ...process.env, PROBE_REPORT: report, NODE_ENV: 'runtime-probe' }
    if (channel === 'dev') {
      launchEnv.ELECTROBUN_CONSOLE = '1'
    } else {
      delete launchEnv.ELECTROBUN_CONSOLE
      for (const key of ['HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA']) {
        launchEnv[key] = join(temp, key)
        mkdirSync(launchEnv[key])
      }
    }
    await run(join(bin, 'launcher' + exe), args, temp, launchEnv,
      timeout ?? 30_000)
    const { executable, ...result } = json(report)
    // Windows TEMP may use an 8.3 alias while Bun returns the long image path.
    assert.equal(realpathSync.native(executable), realpathSync.native(join(bin, 'bun' + exe)))
    assert.deepEqual(result, {
      standalone: true, mainThread: false, version: bun, args, bunArgs: args,
      mode: channel === 'dev' ? 'development' : 'production',
      hook: token, asset: 'asset 雪 ' + token, windows: [],
    })
    console.log('PASS packaged Bun AOT', bun, 'Electrobun', version, os, arch, channel)
  } finally {
    await cleanup(temp)
  }
}

// macOS uses an expanded ad hoc signed canary. On Linux and Windows also
// verify the dev launcher, which forwards arguments through a console.
if (!mac) await exercise('dev')
await exercise('canary')
