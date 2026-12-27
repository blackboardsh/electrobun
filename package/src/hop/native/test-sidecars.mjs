// Run with a sidecar-capable Hutch, a matching native devkit and macOS command line tools.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

if (process.platform !== 'darwin') {
  console.log('SKIP: requires macOS app packaging')
  process.exit(0)
}
if (!process.argv[2]) throw Error('Usage: node test-sidecars.mjs <native devkit> [hutch executable]')
const devkit = resolve(process.argv[2])
const hutch = process.argv[3] ? resolve(process.argv[3]) : 'hutch'
const { product, target } = JSON.parse(readFileSync(join(devkit, 'native-devkit.json'), 'utf8'))
const fixture = join(import.meta.dirname, 'fixture/sidecar')

function run(app, identifier, optimize) {
  const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
  const storage = join(homedir(), 'Library', 'Application Support', 'Electrobun', 'Spark', key)
  assert(!existsSync(storage))
  try {
    execFileSync(join(app, 'Contents/MacOS/launcher'), [], { timeout: 30000, stdio: 'inherit' })
    const failure = join(storage, 'failure')
    if (existsSync(failure)) throw Error(optimize + ' failed ' + readFileSync(failure, 'utf8'))
    assert.equal(readFileSync(join(storage, 'result'), 'utf8'), 'pass')
    const pid = Number(readFileSync(join(storage, 'pid'), 'utf8'))
    assert(Number.isSafeInteger(pid) && pid > 1)
    assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' }, 'witness survived approved quit')
    console.log(optimize, 'passed Spark queue, handles, denial, veto and teardown')
  } finally {
    if (existsSync(storage)) rmSync(storage, { recursive: true })
  }
}

function buildAndRun(optimize) {
  const cwd = mkdtempSync(join(tmpdir(), 'Spark sidecars 雪 '))
  try {
    const identifier = 'org.electrobun.sidecars.' + randomUUID()
    const config = {
      app: { name: 'Sidecar Probe', identifier, version: '0.0.1' },
      release: { generatePatch: false },
      build: {
        mac: { bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false },
        mainProcess: 'spark',
        spark: { entrypoint: 'main.ts', optimize },
        sidecars: {
          echo: { root: 'workers', mainProcess: 'spark', spark: { entrypoint: 'echo.ts' }, launch: { allowArgs: true } },
          witness: { root: 'Vendor 名', binary: 'witness' },
        },
      },
    }
    writeFileSync(join(cwd, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
    writeFileSync(join(cwd, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version: product.version } }))
    writeFileSync(join(cwd, 'view.html'), '<body></body>')
    writeFileSync(join(cwd, 'style.css'), '')
    copyFileSync(join(import.meta.dirname, '../../sdks/hop/starter/icon.png'), join(cwd, 'icon.png'))
    mkdirSync(join(cwd, 'workers'))
    mkdirSync(join(cwd, 'Vendor 名'))
    copyFileSync(join(fixture, 'main.ts'), join(cwd, 'main.ts'))
    copyFileSync(join(fixture, 'echo.ts'), join(cwd, 'workers/echo.ts'))
    execFileSync('xcrun', ['clang', join(fixture, 'witness.c'), '-o', 'Vendor 名/witness'], { cwd })
    execFileSync(hutch, ['electrobun', 'build', '--env=dev'], {
      cwd, stdio: 'inherit', timeout: 240000, env: { ...process.env, HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit },
    })
    const app = join(cwd, 'build', 'dev-' + target.os + '-' + target.arch, 'Sidecar Probe-dev.app')
    execFileSync('codesign', ['--verify', '--strict', '--deep', app], { stdio: 'inherit' })
    // The app seal treats this helper as data. Verify the actual executable
    // from the manifest too, including on Intel where unsigned code can run.
    const sidecars = join(app, 'Contents/Resources/sidecars')
    const { echo } = JSON.parse(readFileSync(join(sidecars, 'sidecars.json'), 'utf8')).sidecars
    assert.equal(echo.runtime, 'spark')
    assert.equal(echo.executable, '_runtimes/spark')
    execFileSync('codesign', ['--verify', '--strict', join(sidecars, echo.executable)], { stdio: 'inherit' })
    // A successful launch alone can't detect a silent fallback to the interpreter.
    assert.equal(existsSync(join(app, 'Contents/Resources/main.wasm')), optimize === 'releaseSmall')
    assert.equal(existsSync(join(app, 'Contents/MacOS/spark-guest.dylib')), optimize === 'releaseFast')
    run(app, identifier, optimize)
  } finally {
    rmSync(cwd, { recursive: true })
  }
}

buildAndRun('releaseSmall')
buildAndRun('releaseFast')
