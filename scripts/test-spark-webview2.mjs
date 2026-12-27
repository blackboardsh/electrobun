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

// IPC receives a native event and posts a command back to the WebView.
// Neither turn should pay a WM_TIMER interval after bootstrap.
const dispatch = join(work, 'windows_dispatch_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++17', '/MT',
  resolve('package/src/hop/native/windows_dispatch_test.cpp'),
  '/Fe' + dispatch, 'user32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(dispatch, [], { stdio: 'inherit', cwd: work, timeout: 10000 })

// Exercise the WGPU-only drop target with Explorer's real IDataObject without
// injecting mouse input into a desktop or opening a drag loop on CI.
const drag = join(work, 'file_drag_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++20', '/utf-8', '/MT', '/DNOMINMAX', '/UNDEBUG',
  resolve('package/src/native/win/file_drag_test.cpp'),
  '/Fe' + drag, 'user32.lib', 'shell32.lib', 'ole32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(drag, [], { stdio: 'inherit', cwd: work, timeout: 15000 })

const appearance = join(work, 'appearance_observer_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++20', '/MT',
  resolve('package/src/native/win/appearance_observer_test.cpp'),
  '/Fe' + appearance, 'user32.lib', 'advapi32.lib', 'windowsapp.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(appearance, [], { stdio: 'inherit', cwd: work, timeout: 15000 })

// The fixture verifies its private, noninteractive window station before writing.
const clipboard = join(work, 'clipboard_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++20', '/utf-8', '/MT',
  resolve('package/src/native/win/clipboard_test.cpp'),
  '/Fe' + clipboard, 'user32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(clipboard, [], { stdio: 'inherit', cwd: work, timeout: 15000 })
