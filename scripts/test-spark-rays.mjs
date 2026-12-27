// Keep the SDK import surface available even for UI-only and unsupported
// runners. Verify the packaged compiler and actual linker, not symbol names.
import { execFile, execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import assert from 'node:assert/strict'
import { compileRayFixture, readRayFixture } from '../package/scripts/stage-spark-shaders.mjs'

export async function testSparkRays({ temp, kit, resources, bin, suffix }) {
  const source = join(temp, 'ray-check.ts')
  const guest = join(resources, 'main.wasm')
  const ray = fileURLToPath(new URL('../package/src/hop/native/ray/', import.meta.url))
  copyFileSync(new URL('../kitchen/src/spark/ray-check.ts', import.meta.url), source)
  writeFileSync(join(resources, 'view.html'), '<main>Checking native ray query support</main>')
  writeFileSync(join(resources, 'style.css'), '')
  let expected = false
  let shader = 'export const shader = ""'
  if (process.platform === 'darwin') {
    const fixture = process.env.ELECTROBUN_SPARK_RAY_FIXTURE
    const translated = fixture || join(temp, 'translated.ts')
    if (!fixture) compileRayFixture(ray, translated)
    shader = readRayFixture(ray, translated)
    // Check the machine independently so a stubbed full runner can't pass
    // unnoticed on a ray-capable Mac. CI VMs can lack Metal entirely.
    const probe = join(temp, 'probe')
    execFileSync('xcrun', ['clang', '-x', 'objective-c', '-mmacosx-version-min=14',
      '-framework', 'Metal', '-framework', 'Foundation', '-o', probe, '-'], {
      input: '#import <Metal/Metal.h>\nint main(void) { @autoreleasepool { id<MTLDevice> d = MTLCreateSystemDefaultDevice(); BOOL ok = d.supportsRaytracing; for (id<MTLDevice> gpu in MTLCopyAllDevices()) ok |= gpu.supportsRaytracing; puts(ok ? "yes" : "no"); } }',
      timeout: 30000,
    })
    const support = execFileSync(probe, { encoding: 'utf8', timeout: 10000 }).trim()
    assert.match(support, /^(yes|no)$/)
    expected = support === 'yes'
  }
  for (const name of ['hop', 'hop-ui']) {
    const enabled = name === 'hop' && expected
    writeFileSync(join(temp, 'ray-fixture.ts'), shader + '\nexport const expected: bool = ' + enabled + '\nexport const portable: bool = ' + (name === 'hop') + '\n')
    execFileSync(process.execPath, [join(kit, 'hop-compiler.mjs'), source, guest], { timeout: 30000 })
    const imports = WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(guest)))
    for (const symbol of ['rayCreate', 'rayCommand']) {
      assert.ok(imports.some(i => i.module === 'hop' && i.name === symbol), 'Missing Spark ray import ' + symbol)
    }
    const file = name + suffix
    if (!existsSync(join(bin, file))) copyFileSync(join(kit, file), join(bin, file))
    const env = { ...process.env }
    if (process.platform === 'linux') {
      env.GDK_BACKEND = 'x11'
      env.LD_LIBRARY_PATH = [bin, env.LD_LIBRARY_PATH].filter(Boolean).join(':')
    }
    const { stderr } = await promisify(execFile)(join(bin, file), ['--kitchen-test'], {
      cwd: bin, env, timeout: 45000, killSignal: 'SIGKILL',
    })
    assert.match(stderr, /^Spark guest quit requested\r?$/m)
    console.log(name, name === 'hop' ? 'portable rays passed' : 'portable rays disabled', enabled ? 'inline rays passed' : 'inline rays disabled')
  }
}
