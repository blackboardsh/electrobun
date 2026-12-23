// Local integration check. Run on the target OS with Zig and WABT available.
import { execFileSync } from 'node:child_process'
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { compile } from './compile.mjs'

const dir = mkdtempSync(join(tmpdir(), 'spark-aot-test-'))
try {
  const wasm = join(dir, 'fixture.wasm')
  // This fixture was assembled by wat2wasm. Imports env.abort,
  // hop.signal and hop.get. start stores 99 before signaling (-9, 2.5).
  // Other exports forward get and abort, trap with unreachable, or grow memory.
  writeFileSync(
    wasm,
    Buffer.from(
      'AGFzbQEAAAABGgVgBH9/f38AYAJ/fABgAX0Bf2AAAGABfwF/AiQDA2VudgVhYm9ydAAAA2hvcAZzaWduYWwAAQNob3ADZ2V0AAIDBgUDAgMDBAUDAQABBy4GBm1lbW9yeQIABXN0YXJ0AAMDZ2V0AAQFYWJvcnQABQR0cmFwAAYEZ3JvdwAHCjgFFwBBAEHjADYCAEF3RAAAAAAAAARAEAELBgAgABACCwwAQQFBAkEDQQQQAAsDAAALBgAgAEAACw==',
      'base64',
    ),
  )
  const os = { darwin: 'macos', linux: 'linux', win32: 'windows' }[process.platform]
  const target = os + '-' + process.arch
  await compile({ wasm, out: join(dir, 'fixture.bin'), target })
  rmSync(wasm)
  execFileSync(
    process.env.ZIG_BINARY || process.env.ZIG || 'zig',
    ['test', fileURLToPath(new URL('./bridge-test.zig', import.meta.url)), '-lc'],
    { cwd: dir, stdio: 'inherit' },
  )
} finally {
  rmSync(dir, { recursive: true, force: true })
}
