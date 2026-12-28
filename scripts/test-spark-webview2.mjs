// Run on a disposable Windows CI profile with the NuGet WebView2 SDK.
import { execFileSync } from 'node:child_process'
import { mkdtempSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { msvcEnvironment } from '../package/scripts/windows-msvc-environment.mjs'

const work = mkdtempSync(join(process.env.RUNNER_TEMP, 'spark-webview-'))
const sdk = join(process.env.RUNNER_TEMP, 'Microsoft.Web.WebView2', 'build', 'native')
const env = msvcEnvironment({ arch: process.arch })
function runWebViewFixture(source, name, profile) {
  const exe = join(work, name + '.exe')
  execFileSync('cl.exe', [
    '/EHsc', '/std:c++20', '/MT', '/utf-8', '/I' + join(sdk, 'include'),
    ...(name === 'session' ? ['/DNOMINMAX'] : []),
    resolve('package/src/native', source),
    '/Fe' + exe, join(sdk, process.arch, 'WebView2LoaderStatic.lib'),
    'user32.lib', 'ole32.lib', 'windowsapp.lib', 'advapi32.lib', 'shlwapi.lib', 'shell32.lib',
  ], { stdio: 'inherit', cwd: work, env })
  execFileSync(exe, [profile], { stdio: 'inherit', cwd: work, timeout: 90000 })
}

runWebViewFixture('shared/webview2_offline_test.cpp', 'session', work)
runWebViewFixture('win/webview2_output_test.cpp', 'output', join(work, 'output-profile'))

// IPC receives a native event and posts a command back to the WebView.
// Neither turn should pay a WM_TIMER interval after bootstrap.
const dispatch = join(work, 'windows_dispatch_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++17', '/MT',
  resolve('package/src/hop/native/windows_dispatch_test.cpp'),
  '/Fe' + dispatch, 'user32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(dispatch, [], { stdio: 'inherit', cwd: work, timeout: 10000 })

const updates = join(work, 'managed_updates_windows_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++17', '/utf-8', '/MT',
  resolve('package/src/hop/native/managed_updates_windows_test.cpp'),
  '/Fe' + updates, 'user32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(updates, [], { stdio: 'inherit', cwd: work, timeout: 10000 })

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

const image = join(work, 'native_image_test.exe')
execFileSync('cl.exe', [
  '/EHsc', '/std:c++20', '/utf-8', '/MT',
  resolve('package/src/native/win/native_image_test.cpp'),
  '/Fe' + image, 'ole32.lib', 'user32.lib', 'gdi32.lib',
], { stdio: 'inherit', cwd: work, env })
execFileSync(image, [], { stdio: 'inherit', cwd: work, timeout: 30000 })
