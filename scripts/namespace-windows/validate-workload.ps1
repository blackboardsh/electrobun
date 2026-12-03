$ErrorActionPreference = 'Stop'
$repository = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$extractor = Join-Path $repository 'package\src\extractor'
$diagnostics = Join-Path $env:RUNNER_TEMP 'namespace-windows-workload'
New-Item -ItemType Directory -Path $diagnostics -Force | Out-Null
Add-Type -Path (Join-Path $PSScriptRoot 'native.cs')
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$session = (Get-Process -Id $PID).SessionId
if ($session -eq 0 -or -not [Environment]::UserInteractive -or $identity.User.Value -eq 'S-1-5-18') { throw 'Workload must run as the real interactive desktop user' }
if ([NamespaceDesktopNative]::NativeArchitecture() -ne 'x64') { throw 'Workload requires native Windows x64' }
if ([NamespaceDesktopNative]::FindWindowW('Shell_TrayWnd', $null) -eq [IntPtr]::Zero) { throw 'Desktop shell notification area is unavailable' }
if ([string]::IsNullOrWhiteSpace($env:ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP)) { throw 'Original scheduled-task user TEMP was not preserved' }
$proof = [ordered]@{
    user = $identity.Name
    sessionId = $session
    userProfile = $env:USERPROFILE
    localAppData = $env:LOCALAPPDATA
    originalUserTemp = $env:ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP
    diagnosticsTemp = $env:TEMP
    tools = @{}
}
foreach ($name in @('node','zig','hutch','cl')) {
    $command = Get-Command $name -ErrorAction Stop
    $proof.tools[$name] = $command.Source
    Write-Host "$name resolves to $($command.Source)"
}
node -e 'if(process.platform!=="win32"||process.arch!=="x64")throw new Error("Expected native Windows x64 Node");console.log("Node "+process.version+" "+process.arch)'
if ($LASTEXITCODE -ne 0) { throw 'Native Node verification failed' }
$zigVersion = (& zig version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $zigVersion -ne '0.17.0') { throw "Expected Zig 0.17.0, got $zigVersion" }
$proof.zigVersion = $zigVersion
hutch --version
if ($LASTEXITCODE -ne 0) { throw 'Hutch version command failed in the desktop context' }
hutch -e 'if(process.platform!=="win32"||process.arch!=="x64")throw new Error("Expected native Windows x64 Hutch runtime");console.log("Hutch runtime "+process.platform+"/"+process.arch)'
if ($LASTEXITCODE -ne 0) { throw 'Hutch runtime failed in the desktop context' }
foreach ($name in @('INCLUDE','LIB','VCToolsInstallDir')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) { throw "MSVC setup variable $name was not transferred" }
}
$fixture = Join-Path $diagnostics ('msvc-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
@'
#include <windows.h>
#include <iostream>
int main() {
    DWORD session = 0;
    if (sizeof(void*) != 8 || !ProcessIdToSessionId(GetCurrentProcessId(), &session) || session == 0) return 23;
    std::cout << "msvc-interactive-ok session=" << session << std::endl;
    return 0;
}
'@ | Set-Content -LiteralPath (Join-Path $fixture 'fixture.cpp') -Encoding UTF8
Push-Location -LiteralPath $fixture
try {
    cl /nologo /EHsc /std:c++17 fixture.cpp /Fe:fixture.exe
    if ($LASTEXITCODE -ne 0) { throw 'Inherited MSVC environment could not compile the fixture' }
    & (Join-Path $fixture 'fixture.exe')
    if ($LASTEXITCODE -ne 0) { throw 'MSVC fixture did not execute in the interactive session' }
} finally { Pop-Location }
$proof.msvc = 'compiled-and-ran'
$proof | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $diagnostics 'environment.json') -Encoding UTF8

Push-Location -LiteralPath $extractor
try {
    zig build -Dtarget=x86_64-windows-gnu -Dcpu=baseline -Doptimize=ReleaseFast -j2 --summary all
    if ($LASTEXITCODE -ne 0) { throw 'Actual Electrobun native extractor build failed' }
    $env:ELECTROBUN_REQUIRE_NORMAL_INSTALLER = '1'
    $env:ELECTROBUN_TEST_DISPOSABLE_WINDOWS_USER = '1'
    $env:ELECTROBUN_TEST_EXTRACTOR = Join-Path $extractor 'zig-out\bin\extractor.exe'
    node --test (Join-Path $extractor 'normal-installer.integration.test.mjs')
    if ($LASTEXITCODE -ne 0) { throw 'Existing normal installer lifecycle assertions failed' }
} finally { Pop-Location }
Write-Host 'Interactive toolchain and existing native installer lifecycle passed.'
