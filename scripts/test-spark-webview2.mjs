// Run on a disposable Windows CI profile with the NuGet WebView2 SDK.
import { execFileSync } from 'node:child_process'
import { mkdtempSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { msvcEnvironment } from '../package/scripts/windows-msvc-environment.mjs'

const work = mkdtempSync(join(process.env.RUNNER_TEMP, 'spark-webview-'))
const sdk = join(process.env.RUNNER_TEMP, 'Microsoft.Web.WebView2', 'build', 'native')
const env = msvcEnvironment({ arch: process.arch })
const exe = join(work, 'session.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++20', '/MT', '/DNOMINMAX', '/I' + join(sdk, 'include'),
  resolve('package/src/native/shared/webview2_offline_test.cpp'),
  '/Fe' + exe, join(sdk, process.arch, 'WebView2LoaderStatic.lib'),
  'user32.lib', 'ole32.lib', 'windowsapp.lib', 'advapi32.lib', 'shlwapi.lib', 'shell32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(exe, [work], { stdio: 'inherit', cwd: work, timeout: 90000 })
