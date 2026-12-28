// Run the platform fixtures against the same translated shaders as the
// packaged runners. No live desktop, display server or physical GPU required.
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

if (!process.argv[2]) throw Error('Expected the directory of staged Spark shaders')
const shaders = resolve(process.argv[2])
const windows = process.platform === 'win32'
if (!windows && process.platform !== 'linux') throw Error('Use test-macos-presenters.sh on macOS')
const temp = mkdtempSync(join(tmpdir(), 'spark-presenters-'))
const run = (exe, args) => execFileSync(exe, args, {
  cwd: import.meta.dirname, stdio: 'inherit', timeout: 180000, windowsHide: true,
})
try {
  const test = join(temp, windows ? 'check.exe' : 'check')
  const source = windows ? 'component_windows_test.cpp' : 'component_linux_test.cpp'
  const flags = windows ? ['-DHOP_TEST_WARP', '-luser32', '-lgdi32'] : ['-ldl', '-lpthread']
  run(process.env.ZIG || 'zig', [
    'c++', '-std=c++17', '-Os', '-fno-exceptions', '-fno-rtti', '-fno-threadsafe-statics',
    '-nostdinc++', '-nostdlib++', '-UNDEBUG', '-DHOP_SPARK_RUNNER', '-I', shaders, source, ...flags, '-o', test,
  ])
  run(test, [])
} finally {
  rmSync(temp, { recursive: true, force: true })
}
