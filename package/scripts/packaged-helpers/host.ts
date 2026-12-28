// Packaged as the actual Bun worker. Every helper must be a declared name.
import { Sidecar, SidecarError, Utils } from 'electrobun/main'
import { cases } from './cases'

type Probe = {
  name: string
  code: number
  marker?: string
  echo?: boolean
  stderr?: string
}

function check(ok: boolean, message: string): asserts ok {
  if (!ok) throw new Error(message)
}

async function exercise({ name, code, marker, echo, stderr }: Probe, env: Record<string,string>) {
  const payload = echo ? Uint8Array.from({ length: 65557 }, (_, i) => (i * 17) & 255)
    : new Uint8Array()
  const expected = echo ? payload : new TextEncoder().encode(marker)
  const diagnostic = new TextEncoder().encode(stderr || '')
  const buffer = new Uint8Array(4093)
  let sent = 0, read = 0, errors = 0, carriageReturn = false
  const child = Sidecar.start(name,{env})
  const deadline = Date.now() + 30000
  let exit = null
  try {
    let stdout = true, stderrOpen = true
    while (stdout || stderrOpen || !exit) {
      check(Date.now() < deadline, 'reply timeout')
      if (sent < payload.length) {
        sent += child.write(payload.subarray(sent)) ?? 0
        if (sent === payload.length) child.closeInput()
      }
      if (stdout) {
        const n = child.read('stdout', buffer)
        if (n === 0) stdout = false
        if (n) {
          for (let i = 0; i < n; i++) {
            // The console helpers write one line via their own platform runtime.
            if (!carriageReturn && marker?.endsWith('\n') && read === expected.length - 1 && buffer[i] === 13) {
              carriageReturn = true
              continue
            }
            check(expected[read] === buffer[i], 'wrong stdout byte at ' + read)
            read++
          }
        }
      }
      if (stderrOpen) {
        const n = child.read('stderr', buffer)
        if (n === 0) stderrOpen = false
        if (n) {
          for (let i = 0; i < n; i++) {
            check(diagnostic[errors] === buffer[i], 'wrong stderr byte at ' + errors)
            errors++
          }
        }
      }
      exit ??= child.wait()
      if (stdout || stderrOpen || !exit) await new Promise(resolve => setTimeout(resolve, 2))
    }
    check(sent === payload.length && read === expected.length && errors === diagnostic.length,
      'wrong transfer size ' + JSON.stringify({sent, read, errors, exit, wantIn: payload.length, wantOut: expected.length, wantError: diagnostic.length}))
    check(exit.kind === 'exited' && exit.code === code, 'wrong exit ' + JSON.stringify(exit))
  } finally {
    child.release()
  }
  child.release()
  let retired = false
  try { child.wait() } catch (error) {
    retired = error instanceof SidecarError && error.status === 'invalid_handle'
  }
  check(retired, 'released handle still usable')
  return { name, code, stdin: sent, stdout: read, stderr: errors, retired }
}

async function run() {
  for(const keys of ["", "SYSTEMROOT", "WINDIR", "TEMP", "TMP", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "COMSPEC", "PATH", "SYSTEMROOT WINDIR TEMP TMP USERPROFILE APPDATA LOCALAPPDATA COMSPEC PATH"]) {
    const env = Object.fromEntries(keys.split(" ").filter(k=>k&&process.env[k]).map(k=>[k,process.env[k]!]))
    try {
      const result = await exercise(cases[0],env)
      console.log('CONTROL_RESULT', keys || 'none', JSON.stringify(result))
    } catch (error) { console.log('CONTROL_RESULT', keys || 'none', String(error)) }
  }
}
run().then(()=>Utils.quit(0),()=>Utils.quit(1))

