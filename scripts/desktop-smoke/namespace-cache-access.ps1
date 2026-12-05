param(
    [Parameter(Mandatory=$true)][string]$CachePath,
    [ValidateSet('grant','probe')][string]$Mode = 'grant'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$utf8 = [Text.UTF8Encoding]::new($false)

function Assert-Cache([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Resolve-Cache {
    $json = & node (Join-Path $PSScriptRoot 'namespace-cache-paths.mjs') $CachePath
    Assert-Cache ($LASTEXITCODE -eq 0) 'Could not validate the desktop smoke cache mount.'
    $paths = $json | ConvertFrom-Json
    Assert-Cache ((Get-Item -LiteralPath $paths.path -Force).LinkType -eq 'Junction') 'Expected an action-created cache junction.'
    return $paths
}
function Assert-SameCache($Current, $Expected) {
    foreach ($key in @('path','root','target')) {
        Assert-Cache ([string]::Equals($Current.$key, $Expected.$key, [StringComparison]::OrdinalIgnoreCase)) 'Desktop smoke cache mount changed.'
    }
}
function Write-NewFile([string]$Path, [string]$Value) {
    $file = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $bytes = $utf8.GetBytes($Value); $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
}

Assert-Cache ($IsWindows -and $env:GITHUB_ACTIONS -ceq 'true' -and $env:RUNNER_OS -ceq 'Windows' -and
    $env:RUNNER_NAME -like 'nsc-runner-*' -and $env:ELECTROBUN_WINDOWS_DESKTOP_BRIDGE -ceq '1') 'Cache access setup requires a Namespace Windows desktop runner.'
$callerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if (-not ('NamespaceDesktopNative' -as [type])) { Add-Type -Path (Join-Path $repository 'scripts/namespace-windows/native.cs') }
Assert-Cache ([NamespaceDesktopNative]::NativeArchitecture() -eq 'x64' -and
    [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString() -eq 'X64') 'Cache access setup requires native x64 execution.'
$paths = Resolve-Cache

if ($Mode -eq 'probe') {
    Assert-Cache ($env:SMOKE_CACHE_PROBE_NONCE -cmatch '^[a-f0-9]{32}$') 'Missing cache probe nonce.'
    Assert-Cache ($callerSid -eq $env:SMOKE_CACHE_PROBE_SID -and
        (Get-Process -Id $PID).SessionId -eq [int]$env:SMOKE_CACHE_PROBE_SESSION) 'Cache probe did not run as the selected desktop user.'
    Assert-Cache ([Environment]::UserInteractive -and [NamespaceDesktopNative]::WindowStation() -eq 'WinSta0' -and
        [NamespaceDesktopNative]::InputDesktop() -eq 'Default') 'Cache probe lacks the interactive desktop.'
    Assert-Cache ([string]::Equals($paths.target, $env:SMOKE_CACHE_PROBE_TARGET, [StringComparison]::OrdinalIgnoreCase)) 'Desktop cache target differs from SYSTEM target.'
    $stem = Join-Path $paths.path ".desktop-smoke-access-$($env:SMOKE_CACHE_PROBE_NONCE)"
    Assert-Cache ([IO.File]::ReadAllText("$stem.system", $utf8) -ceq $env:SMOKE_CACHE_PROBE_NONCE) 'Desktop could not read the SYSTEM sentinel.'
    [IO.File]::Move("$stem.system", "$stem.returned")
    [IO.File]::AppendAllText("$stem.returned", ':desktop', $utf8)
    Write-NewFile "$stem.created" $callerSid
    [IO.File]::Move("$stem.created", "$stem.renamed")
    [IO.File]::Delete("$stem.renamed")
    Assert-Cache (-not (Test-Path -LiteralPath "$stem.created") -and -not (Test-Path -LiteralPath "$stem.renamed")) 'Desktop sentinel cleanup failed.'
    Assert-SameCache (Resolve-Cache) $paths
    exit 0
}

Assert-Cache ($callerSid -eq 'S-1-5-18') 'Cache access grants must run as the Namespace SYSTEM worker.'
$currentSession = (Get-Process -Id $PID).SessionId
$sessions = @([NamespaceDesktopNative]::Sessions() | Where-Object { $_.Id -gt 0 -and $_.State -eq 0 -and -not [string]::IsNullOrWhiteSpace($_.User) })
Assert-Cache ($sessions.Count -gt 0) 'No active desktop user is available.'
$consoleSession = [NamespaceDesktopNative]::WTSGetActiveConsoleSessionId()
# Keep selection identical to invoke-interactive.ps1.
$selected = $sessions | Sort-Object @{Expression={ $_.Id -ne $currentSession }}, @{Expression={ $_.Id -ne $consoleSession }}, Id | Select-Object -First 1
$account = if ($selected.Domain) { "$($selected.Domain)\$($selected.User)" } else { $selected.User }
$desktopSid = ([Security.Principal.NTAccount]::new($account)).Translate([Security.Principal.SecurityIdentifier])

# Ancestors only allow traversal, without inheritance or directory listing.
# Full read/write inheritance is confined to this dedicated cache subtree.
foreach ($ancestor in $paths.ancestors) {
    $acl = Get-Acl -LiteralPath $ancestor
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($desktopSid, 'Traverse', 'None', 'None', 'Allow')
    [void]$acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $ancestor -AclObject $acl
}
$acl = Get-Acl -LiteralPath $paths.target
foreach ($grant in @(@('S-1-5-18','FullControl'), @($desktopSid.Value,'Modify'))) {
    $sid = [Security.Principal.SecurityIdentifier]::new($grant[0])
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, $grant[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    [void]$acl.AddAccessRule($rule)
}
Set-Acl -LiteralPath $paths.target -AclObject $acl
Assert-SameCache (Resolve-Cache) $paths

$nonce = [Guid]::NewGuid().ToString('N')
$stem = Join-Path $paths.path ".desktop-smoke-access-$nonce"
$variables = @{
    SMOKE_TOOLCHAIN_CACHE = $paths.path; SMOKE_CACHE_PROBE_NONCE = $nonce;
    SMOKE_CACHE_PROBE_SID = $desktopSid.Value; SMOKE_CACHE_PROBE_SESSION = [string]$selected.Id;
    SMOKE_CACHE_PROBE_TARGET = $paths.target
}
$previous = @{}
$diagnostics = Join-Path $env:RUNNER_TEMP "desktop-smoke-results/cache-access-$nonce"
try {
    Write-NewFile "$stem.system" $nonce
    foreach ($name in $variables.Keys) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $variables[$name], 'Process')
    }
    $powershell = (Get-Process -Id $PID).Path
    & $powershell -NoLogo -NoProfile -NonInteractive -File (Join-Path $repository 'scripts/namespace-windows/invoke-interactive.ps1') `
        -CommandFile (Join-Path $PSScriptRoot 'namespace-cache-probe.ps1') -WorkingDirectory $repository `
        -TimeoutSeconds 120 -ExpectedArchitecture x64 -DiagnosticsDirectory $diagnostics
    Assert-Cache ($LASTEXITCODE -eq 0) 'Interactive cache access probe failed.'
    $receipts = @(Get-ChildItem -LiteralPath $diagnostics -Filter 'bridge-*.json' -File)
    Assert-Cache ($receipts.Count -eq 1) 'Expected one cache access bridge receipt.'
    $receipt = [IO.File]::ReadAllText($receipts[0].FullName, $utf8) | ConvertFrom-Json
    Assert-Cache ($receipt.status -ceq 'passed' -and $receipt.exitCode -eq 0 -and @($receipt.cleanupErrors).Count -eq 0) 'Cache access bridge cleanup did not complete.'
    Assert-SameCache (Resolve-Cache) $paths
    Assert-Cache ([IO.File]::ReadAllText("$stem.returned", $utf8) -ceq "${nonce}:desktop") 'SYSTEM could not read the desktop sentinel.'
    Write-Host 'Namespace desktop smoke cache: SYSTEM and desktop create/read/rename/delete access verified.'
} finally {
    foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
    Assert-SameCache (Resolve-Cache) $paths
    foreach ($suffix in @('system','returned','created','renamed')) {
        if ([IO.File]::Exists("$stem.$suffix")) { [IO.File]::Delete("$stem.$suffix") }
        Assert-Cache (-not (Test-Path -LiteralPath "$stem.$suffix")) 'Cache access sentinel cleanup failed.'
    }
}
