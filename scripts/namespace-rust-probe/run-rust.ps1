$ErrorActionPreference = 'Stop'
$output = $env:ELECTROBUN_RUST_PROBE_OUTPUT
& (Join-Path $PSScriptRoot 'record-locale.ps1') -OutputFile (Join-Path $output 'workload-locale.json')
$current = Get-Process -Id $PID
$isSystem = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq 'S-1-5-18'
$mode = $env:ELECTROBUN_RUST_PROBE_MODE
if ($mode -eq 'namespace-system') {
    if (-not $isSystem -or $current.SessionId -ne 0) { throw 'Namespace baseline must execute as SYSTEM in session 0' }
} elseif ($mode -eq 'namespace-interactive' -and ($isSystem -or $current.SessionId -eq 0 -or -not [Environment]::UserInteractive)) {
    throw 'Interactive probe must execute as the logged-in desktop user'
}
if ([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString() -ne 'X64') { throw 'Expected native Windows x64' }
foreach ($name in @('INCLUDE','LIB','VCToolsInstallDir')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) { throw "Missing inherited MSVC variable $name" }
}
$context = [ordered]@{
    mode = $mode
    variant = $env:ELECTROBUN_RUST_PROBE_VARIANT
    timestamp = [DateTime]::UtcNow.ToString('o')
    pid = $PID
    sessionId = $current.SessionId
    isSystem = $isSystem
    userInteractive = [Environment]::UserInteractive
    priorityClass = $current.PriorityClass.ToString()
    hutch = (Get-Command hutch -ErrorAction Stop).Source
    cl = (Get-Command cl -ErrorAction Stop).Source
    rustSource = (Get-Content -LiteralPath src/shared/rust-version.ts -Raw).Trim()
    hutchPin = (Get-Content -LiteralPath hutch.config.ts -First 1)
}
$context | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $output 'execution-context.json') -Encoding utf8
$context | ConvertTo-Json -Depth 5 | Write-Host
$hutchVersion = (& hutch --version | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Cannot record project-selected Hutch version' }
# This is Hutch's pinned default script runtime, as in the release VM job.
# Record it rather than selecting the separately pinned application runtime.
$runtimeJson = (& hutch -p 'JSON.stringify({platform:process.platform,arch:process.arch,bun:process.versions.bun,node:process.versions.node,cottontail:process.versions.cottontail,executable:process.execPath})' | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Hutch default runtime probe failed' }
$runtime = $runtimeJson | ConvertFrom-Json
$context.hutchReportedVersion = $hutchVersion
$context.runtime = $runtime
$context | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $output 'execution-context.json') -Encoding utf8
Write-Host "Hutch project version: $hutchVersion; default runtime: $runtimeJson"
if ($env:HUTCH_ACTIVE_CHANNEL -ne 'canary' -or $runtime.bun -ne '1.4.4' -or $runtime.node -ne '26.3.0' -or $runtime.platform -ne 'win32' -or $runtime.arch -ne 'x64' -or $runtime.cottontail) {
    throw 'Expected beta4 canary Hutch default script runtime: native Windows x64 Bun1.4.4 / Node26.3.0'
}
Write-Host 'Running independent archive fixtures with the proposed native extractor.'
node --test scripts/windows-tar.test.mjs ../.github/actions/setup-windows-tar/archive-capabilities.test.mjs
if ($LASTEXITCODE -ne 0) { throw 'Native tar archive/override regression tests failed' }
node --test --test-name-pattern=ZIP scripts/windows-release-validation.test.mjs
if ($LASTEXITCODE -ne 0) { throw 'Existing cold ZIP extraction regressions failed' }
hutch build.ts --vendor-rust-only
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
node (Join-Path $PSScriptRoot 'probe-cef.mjs')
exit $LASTEXITCODE
