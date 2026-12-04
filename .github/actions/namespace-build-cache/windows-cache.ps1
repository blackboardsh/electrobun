param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('initialize','identity','grant-access','probe')][string]$Mode,
    [string]$StateFile
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$utf8 = [Text.UTF8Encoding]::new($false)

function Assert-CacheCondition([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Resolve-CacheApplication([string]$Name) {
    # Application discovery can return every PATH match. Preserve PATH order
    # and pass one executable path, including any spaces, to ProcessStartInfo.
    $command = Get-Command -Name $Name -CommandType Application -ErrorAction Stop | Select-Object -First 1
    return $command.Source
}

function Invoke-CacheProcess([string]$Executable, [string[]]$Arguments, [int]$TimeoutSeconds = 30) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.WorkingDirectory = $repository
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        Assert-CacheCondition ($process.Start()) 'Could not start cache prerequisite.'
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill($true)
            [void]$process.WaitForExit(5000)
            throw "Cache prerequisite exceeded its $TimeoutSeconds second deadline."
        }
        # A descendant can retain redirected handles after its parent exits.
        # Do not let draining those pipes bypass the process deadline.
        $drain = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdout, $stderr))
        if (-not $drain.Wait(5000)) { throw 'Cache prerequisite output did not close within its drain deadline.' }
        $output = $stdout.GetAwaiter().GetResult()
        $errors = $stderr.GetAwaiter().GetResult()
        Assert-CacheCondition (($output.Length + $errors.Length) -le 262144) 'Cache prerequisite output exceeded its bound.'
        Assert-CacheCondition ($process.ExitCode -eq 0) "Cache prerequisite failed ($($process.ExitCode)): $errors"
        return $output
    } finally {
        try {
            if (-not $process.HasExited) { $process.Kill($true); [void]$process.WaitForExit(5000) }
        } catch { }
        $process.Dispose()
    }
}

function Write-CacheJson([string]$Path, $Value) {
    $pending = "$Path.pending"
    [IO.File]::WriteAllText($pending, ($Value | ConvertTo-Json -Depth 12) + "`n", $utf8)
    Move-Item -LiteralPath $pending -Destination $Path -Force
}

function Write-CacheIdentityError($Failure) {
    # The identity probes already omit environment and tool-output dumps from
    # their errors. Retain a bounded diagnostic even when our caller hides stderr.
    $message = [string]$Failure.Exception.Message
    Write-CacheJson (Join-Path $diagnostics 'windows-identity-error.json') ([ordered]@{
        schema = 1; status = 'failed'; stage = 'collect-identity';
        exceptionType = $Failure.Exception.GetType().FullName;
        message = $message.Substring(0, [Math]::Min($message.Length, 8192));
        truncated = $message.Length -gt 8192
    })
}

function Get-CachePaths([string]$Command) {
    $json = Invoke-CacheProcess $node @((Join-Path $PSScriptRoot 'windows-cache-paths.mjs'), $Command)
    return $json | ConvertFrom-Json
}

function Get-DesktopContext {
    $currentSession = (Get-Process -Id $PID).SessionId
    $sessions = @([NamespaceDesktopNative]::Sessions() | Where-Object {
        $_.Id -gt 0 -and $_.State -eq 0 -and -not [string]::IsNullOrWhiteSpace($_.User)
    })
    Assert-CacheCondition ($sessions.Count -gt 0) 'No active desktop user is available for the cache access proof.'
    $consoleSession = [NamespaceDesktopNative]::WTSGetActiveConsoleSessionId()
    # Match the existing bridge's session selection exactly.
    $selected = $sessions | Sort-Object @{Expression={ $_.Id -ne $currentSession }}, @{Expression={ $_.Id -ne $consoleSession }}, Id | Select-Object -First 1
    $account = if ($selected.Domain) { "$($selected.Domain)\$($selected.User)" } else { $selected.User }
    $sid = ([Security.Principal.NTAccount]::new($account)).Translate([Security.Principal.SecurityIdentifier]).Value
    return @{ sid = $sid; sessionId = [int]$selected.Id }
}

function Assert-SamePaths($Actual, $Expected) {
    Assert-CacheCondition (@($Actual).Count -eq 6 -and @($Expected).Count -eq 6) 'Expected exactly six Windows cache paths.'
    for ($index = 0; $index -lt 6; $index++) {
        Assert-CacheCondition ($Actual[$index].name -ceq $Expected[$index].name) 'Windows cache path names changed.'
        Assert-CacheCondition ([string]::Equals($Actual[$index].path, $Expected[$index].path, [StringComparison]::OrdinalIgnoreCase)) 'Windows cache paths changed.'
    }
}

function Assert-SameRuntimePaths($Actual, $Expected, [bool]$Resolved = $true) {
    Assert-CacheCondition (@($Actual).Count -eq 4 -and @($Expected).Count -eq 4) 'Expected exactly four ordinary Zig runtime directories.'
    for ($index = 0; $index -lt 4; $index++) {
        Assert-CacheCondition ($Actual[$index].name -ceq $Expected[$index].name) 'Zig runtime directory names changed.'
        $keys = @('path', 'parent')
        if ($Resolved) { $keys += @('target', 'parentTarget') }
        foreach ($key in $keys) {
            Assert-CacheCondition ([string]::Equals($Actual[$index].$key, $Expected[$index].$key, [StringComparison]::OrdinalIgnoreCase)) 'Zig runtime directory path or target changed.'
        }
    }
}

function Initialize-RuntimeDirectories($RuntimePaths) {
    Assert-CacheCondition (@($RuntimePaths).Count -eq 4) 'Expected exactly four ordinary Zig runtime directories.'
    foreach ($runtime in $RuntimePaths) {
        foreach ($directory in @($runtime.parent, $runtime.path)) {
            if (Test-Path -LiteralPath $directory) {
                $item = Get-Item -LiteralPath $directory -Force
                Assert-CacheCondition ($item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) 'Zig runtime directory must be an ordinary directory.'
            } else {
                New-Item -ItemType Directory -Path $directory -ErrorAction Stop | Out-Null
            }
        }
        Assert-CacheCondition (@(Get-ChildItem -LiteralPath $runtime.path -Force).Count -eq 0) 'Zig runtime scratch must start empty.'
    }
}

function Read-CacheState {
    Assert-CacheCondition (-not [string]::IsNullOrWhiteSpace($StateFile)) 'A Windows cache state file is required.'
    Assert-CacheCondition ([string]::Equals([IO.Path]::GetFullPath($StateFile), $expectedState, [StringComparison]::OrdinalIgnoreCase)) 'Unexpected Windows cache state location.'
    $file = Get-Item -LiteralPath $StateFile -Force
    Assert-CacheCondition (-not $file.PSIsContainer -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $file.Length -lt 65536) 'Invalid Windows cache state file.'
    $state = [IO.File]::ReadAllText($StateFile, $utf8) | ConvertFrom-Json
    Assert-CacheCondition ($state.schema -eq 1 -and $state.nonce -cmatch '^[a-f0-9]{32}$') 'Invalid Windows cache state schema or nonce.'
    Assert-CacheCondition ($state.runId -ceq $env:GITHUB_RUN_ID -and $state.runAttempt -ceq $env:GITHUB_RUN_ATTEMPT) 'Windows cache state belongs to another job.'
    $expected = Get-CachePaths 'initialize'
    Assert-SamePaths $state.paths $expected.paths
    Assert-SameRuntimePaths $state.runtimePaths $expected.runtimePaths $false
    return $state
}

function Assert-SameMounts($Actual, $Expected) {
    Assert-SamePaths $Actual.paths $Expected.paths
    Assert-SameRuntimePaths $Actual.runtimePaths $Expected.runtimePaths
    Assert-CacheCondition ([string]::Equals($Actual.cacheRoot, $Expected.cacheRoot, [StringComparison]::OrdinalIgnoreCase)) 'Namespace cache root changed.'
    for ($index = 0; $index -lt 6; $index++) {
        Assert-CacheCondition ([string]::Equals($Actual.paths[$index].target, $Expected.paths[$index].target, [StringComparison]::OrdinalIgnoreCase)) 'Namespace cache junction target changed.'
    }
}

function New-ProbeFile([string]$Path, [string]$Content) {
    $file = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = $utf8.GetBytes($Content)
        $file.Write($bytes, 0, $bytes.Length)
    } finally { $file.Dispose() }
}

function Test-OwnFileOperations([string]$Directory, [string]$Stem, [string]$Content) {
    $original = Join-Path $Directory "$Stem.own"
    $renamed = Join-Path $Directory "$Stem.renamed"
    New-ProbeFile $original $Content
    Assert-CacheCondition ([IO.File]::ReadAllText($original, $utf8) -ceq $Content) 'Cache write/read proof did not match.'
    [IO.File]::Move($original, $renamed)
    [IO.File]::Delete($renamed)
    Assert-CacheCondition (-not [IO.File]::Exists($original) -and -not [IO.File]::Exists($renamed)) 'Cache rename/delete proof did not complete.'
}

# These helpers are only for Namespace's ephemeral native x64 CI workers.
Assert-CacheCondition ($IsWindows -and $env:GITHUB_ACTIONS -ceq 'true' -and
    $env:RUNNER_OS -ceq 'Windows' -and $env:RUNNER_NAME -like 'nsc-runner-*' -and
    $env:ELECTROBUN_WINDOWS_DESKTOP_BRIDGE -ceq '1' -and
    -not [string]::IsNullOrWhiteSpace($env:NSC_CACHE_PATH)) 'Windows cache setup requires a Namespace Windows CI runner.'
Assert-CacheCondition ([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString() -eq 'X64' -and
    [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -eq 'X64') 'Windows cache setup requires native x64 execution.'
$callerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($Mode -ne 'probe') { Assert-CacheCondition ($callerSid -eq 'S-1-5-18') 'Windows cache setup must run as the Namespace SYSTEM worker.' }
$node = Resolve-CacheApplication 'node'
$diagnostics = Join-Path $env:RUNNER_TEMP 'electrobun-namespace-cache'
$expectedState = [IO.Path]::GetFullPath((Join-Path $diagnostics 'windows-state.json'))
if (-not ('NamespaceDesktopNative' -as [type])) { Add-Type -Path (Join-Path $repository 'scripts/namespace-windows/native.cs') }
Assert-CacheCondition ([NamespaceDesktopNative]::NativeArchitecture() -eq 'x64') 'Windows cache host architecture changed.'

if ($Mode -eq 'initialize') {
    $paths = Get-CachePaths 'initialize'
    $desktop = Get-DesktopContext
    New-Item -ItemType Directory -Path $diagnostics -Force | Out-Null
    # The cache action creates the final junction. Only its ordinary parent is
    # created here; do not mount or move Hutch's managed store.
    New-Item -ItemType Directory -Path (Split-Path -Parent $paths.zigGlobal) -Force | Out-Null
    # Zig's test scratch is cwd/.zig-cache/tmp even with --cache-dir. Compiler
    # caches live separately; leave runtime fixtures on the ordinary workspace.
    Initialize-RuntimeDirectories $paths.runtimePaths
    $runtime = Get-CachePaths 'runtime-resolve'
    Assert-SameRuntimePaths $runtime.runtimePaths $paths.runtimePaths $false
    $state = [ordered]@{ schema = 1; nonce = [Guid]::NewGuid().ToString('N'); runId = $env:GITHUB_RUN_ID;
        runAttempt = $env:GITHUB_RUN_ATTEMPT; desktopSid = $desktop.sid; desktopSession = $desktop.sessionId;
        zigGlobal = $paths.zigGlobal; paths = @($paths.paths); runtimePaths = @($runtime.runtimePaths) }
    Write-CacheJson $expectedState $state
    foreach ($entry in @("zig-global=$($paths.zigGlobal)", "state-file=$expectedState", "desktop-sid=$($desktop.sid)")) {
        [IO.File]::AppendAllText($env:GITHUB_OUTPUT, $entry + "`n", $utf8)
    }
    # This is a job default. Explicit per-fixture child environments still win.
    [IO.File]::AppendAllText($env:GITHUB_ENV, "ZIG_GLOBAL_CACHE_DIR=$($paths.zigGlobal)`n", $utf8)
    [IO.File]::AppendAllText($env:GITHUB_ENV, "ZIG_LOCAL_CACHE_DIR=.zig-cache/compiler`n", $utf8)
    exit 0
}

if ($Mode -eq 'identity') {
    New-Item -ItemType Directory -Path $diagnostics -Force | Out-Null
    try {
        $identity = Invoke-CacheProcess $node @((Join-Path $PSScriptRoot 'windows-cache-identity.mjs'), '--diagnostics-directory', $diagnostics) 120
        $parsed = $identity | ConvertFrom-Json
        Write-CacheJson (Join-Path $diagnostics 'windows-identity.json') $parsed
        [Console]::Out.WriteLine(($parsed | ConvertTo-Json -Depth 8 -Compress))
    } catch {
        $failure = $_
        try { Write-CacheIdentityError $failure } catch { [Console]::Error.WriteLine('Could not write the Windows identity error receipt.') }
        throw $failure
    }
    exit 0
}

$state = Read-CacheState
$mounted = Get-CachePaths 'resolve'
Assert-SamePaths $mounted.paths $state.paths
Assert-SameRuntimePaths $mounted.runtimePaths $state.runtimePaths
foreach ($path in $mounted.paths) {
    $item = Get-Item -LiteralPath $path.path -Force
    Assert-CacheCondition ($item.PSIsContainer -and $item.LinkType -eq 'Junction') 'Windows cache mount is not a directory junction.'
}
$stem = ".electrobun-cache-access-$($state.nonce)"

if ($Mode -eq 'probe') {
    Assert-CacheCondition ($callerSid -eq $state.desktopSid -and (Get-Process -Id $PID).SessionId -eq $state.desktopSession) 'Cache probe did not execute as the selected desktop user.'
    Assert-CacheCondition ([Environment]::UserInteractive -and [NamespaceDesktopNative]::WindowStation() -eq 'WinSta0' -and [NamespaceDesktopNative]::InputDesktop() -eq 'Default') 'Cache probe lacks the existing interactive desktop.'
    Assert-SameMounts $mounted $state.mounts
    $checks = @()
    foreach ($path in $mounted.paths) {
        $source = Join-Path $path.path "$stem.from-system"
        $destination = Join-Path $path.path "$stem.from-desktop"
        $payload = "system:$($state.nonce):$($path.name)"
        Assert-CacheCondition ([IO.File]::ReadAllText($source, $utf8) -ceq $payload) 'Desktop user could not read the SYSTEM cache sentinel.'
        [IO.File]::Move($source, $destination)
        [IO.File]::AppendAllText($destination, "`ndesktop:$($state.nonce):$($path.name)", $utf8)
        Test-OwnFileOperations $path.path "$stem.desktop" "desktop:$($state.nonce):$($path.name)"
        New-ProbeFile (Join-Path $path.path "$stem.desktop-created") "created-by-desktop:$($state.nonce):$($path.name)"
        $checks += @{ name = $path.name; path = $path.path; target = $path.target; passed = $true }
    }
    $runtimeChecks = @()
    foreach ($runtime in $mounted.runtimePaths) {
        Test-OwnFileOperations $runtime.path "$stem.desktop" "desktop-runtime:$($state.nonce):$($runtime.name)"
        $runtimeChecks += @{ name = $runtime.name; path = $runtime.path; parent = $runtime.parent;
            target = $runtime.target; parentTarget = $runtime.parentTarget; passed = $true }
    }
    Assert-SameMounts (Get-CachePaths 'resolve') $mounted
    Write-CacheJson (Join-Path $diagnostics 'windows-desktop-access.json') @{
        schema = 1; status = 'passed'; nonce = $state.nonce; sid = $callerSid;
        sessionId = $state.desktopSession; paths = $checks; runtimePaths = $runtimeChecks
    }
    exit 0
}

$desktop = Get-DesktopContext
Assert-CacheCondition ($desktop.sid -eq $state.desktopSid -and $desktop.sessionId -eq $state.desktopSession) 'Selected desktop identity changed since cache initialization.'
$state | Add-Member -NotePropertyName mounts -NotePropertyValue $mounted -Force
Write-CacheJson $expectedState $state
$receipt = [ordered]@{ schema = 1; status = 'failed'; nonce = $state.nonce; systemSid = $callerSid;
    desktopSid = $state.desktopSid; desktopSession = $state.desktopSession; cacheRoot = $mounted.cacheRoot;
    paths = @($mounted.paths); runtimePaths = @($mounted.runtimePaths); runtimeScratchVerified = $false;
    bridgeCleanupVerified = $false; sentinelCleanupComplete = $false; cleanupComplete = $false }
$failure = $null
$previousState = $env:ELECTROBUN_NAMESPACE_CACHE_STATE
try {
    foreach ($path in $mounted.paths) {
        # Modify only these six canonical cache targets. Keep all pre-existing
        # rules; never grant access to the volume root, Users or Everyone.
        $acl = Get-Acl -LiteralPath $path.target
        foreach ($grant in @(@('S-1-5-18', 'FullControl'), @($state.desktopSid, 'Modify'))) {
            $sid = [Security.Principal.SecurityIdentifier]::new($grant[0])
            $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, $grant[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            [void]$acl.AddAccessRule($rule)
        }
        Set-Acl -LiteralPath $path.target -AclObject $acl
        Test-OwnFileOperations $path.path "$stem.system" "system:$($state.nonce):$($path.name)"
        New-ProbeFile (Join-Path $path.path "$stem.from-system") "system:$($state.nonce):$($path.name)"
    }
    foreach ($runtime in $mounted.runtimePaths) {
        Test-OwnFileOperations $runtime.path "$stem.system" "system-runtime:$($state.nonce):$($runtime.name)"
    }
    Assert-SameMounts (Get-CachePaths 'resolve') $mounted
    $env:ELECTROBUN_NAMESPACE_CACHE_STATE = $expectedState
    $powershell = (Get-Process -Id $PID).Path
    $bridgeDiagnostics = Join-Path $diagnostics "windows-cache-bridge-$($state.nonce)"
    [void](Invoke-CacheProcess $powershell @('-NoLogo','-NoProfile','-NonInteractive','-File',
        (Join-Path $repository 'scripts/namespace-windows/invoke-interactive.ps1'),
        '-CommandFile',(Join-Path $PSScriptRoot 'windows-cache-probe.ps1'), '-WorkingDirectory',$repository,
        '-TimeoutSeconds','120','-ExpectedArchitecture','x64',
        '-DiagnosticsDirectory',$bridgeDiagnostics) 150)
    $bridgeReports = @(Get-ChildItem -LiteralPath $bridgeDiagnostics -Filter 'bridge-*.json' -File)
    Assert-CacheCondition ($bridgeReports.Count -eq 1) 'Expected one completed cache bridge receipt.'
    $bridgeReceipt = [IO.File]::ReadAllText($bridgeReports[0].FullName, $utf8) | ConvertFrom-Json
    Assert-CacheCondition ($bridgeReceipt.status -ceq 'passed' -and $bridgeReceipt.exitCode -eq 0 -and
        @($bridgeReceipt.cleanupErrors).Count -eq 0) 'Cache bridge cleanup was not confirmed.'
    $receipt.bridgeCleanupVerified = $true
    $proof = [IO.File]::ReadAllText((Join-Path $diagnostics 'windows-desktop-access.json'), $utf8) | ConvertFrom-Json
    Assert-CacheCondition ($proof.schema -eq 1 -and $proof.status -ceq 'passed' -and $proof.nonce -ceq $state.nonce -and
        $proof.sid -eq $state.desktopSid -and $proof.sessionId -eq $state.desktopSession) 'Desktop cache access receipt did not match this proof.'
    Assert-SamePaths $proof.paths $mounted.paths
    Assert-SameRuntimePaths $proof.runtimePaths $mounted.runtimePaths
    Assert-SameMounts (Get-CachePaths 'resolve') $mounted
    for ($index = 0; $index -lt 6; $index++) {
        $path = $mounted.paths[$index]
        Assert-CacheCondition ($proof.paths[$index].passed -eq $true -and
            [string]::Equals($proof.paths[$index].target, $path.target, [StringComparison]::OrdinalIgnoreCase)) 'Desktop cache target proof did not match.'
        $returned = Join-Path $path.path "$stem.from-desktop"
        $expected = "system:$($state.nonce):$($path.name)`ndesktop:$($state.nonce):$($path.name)"
        Assert-CacheCondition ([IO.File]::ReadAllText($returned, $utf8) -ceq $expected) 'SYSTEM could not read the desktop cache sentinel.'
        [IO.File]::Delete($returned)
        $desktopCreated = Join-Path $path.path "$stem.desktop-created"
        Assert-CacheCondition ([IO.File]::ReadAllText($desktopCreated, $utf8) -ceq "created-by-desktop:$($state.nonce):$($path.name)") 'SYSTEM could not read a desktop-created cache file.'
        [IO.File]::Delete($desktopCreated)
    }
    foreach ($runtime in $proof.runtimePaths) {
        Assert-CacheCondition ($runtime.passed -eq $true) 'Desktop runtime scratch proof did not complete.'
    }
    $receipt.runtimeScratchVerified = $true
    $receipt.status = 'passed'
} catch {
    $failure = $_
    $receipt.error = $_.Exception.Message
} finally {
    $env:ELECTROBUN_NAMESPACE_CACHE_STATE = $previousState
    try {
        Assert-SameMounts (Get-CachePaths 'resolve') $mounted
        foreach ($path in @($mounted.paths) + @($mounted.runtimePaths)) {
            foreach ($suffix in @('from-system','from-desktop','system.own','system.renamed','desktop.own','desktop.renamed','desktop-created')) {
                $file = Join-Path $path.path "$stem.$suffix"
                if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
                Assert-CacheCondition (-not (Test-Path -LiteralPath $file)) 'Cache access sentinel cleanup was incomplete.'
            }
        }
        $receipt.sentinelCleanupComplete = $true
        $receipt.cleanupComplete = $receipt.bridgeCleanupVerified
    } catch {
        $receipt.status = 'failed'
        $receipt.cleanupError = $_.Exception.Message
        if (-not $failure) { $failure = $_ }
    }
    Write-CacheJson (Join-Path $diagnostics 'windows-access.json') $receipt
}
if ($failure) { throw $failure }
exit 0
