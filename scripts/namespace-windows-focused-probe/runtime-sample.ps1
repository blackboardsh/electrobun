param([ValidateRange(0, 2147483647)][int]$RootProcessId = 0)

$ErrorActionPreference = 'Stop'

function Test-ProcessDescendant([int]$ProcessId, [int]$RootId, [hashtable]$Parents) {
    if ($RootId -eq 0) { return $null }
    $visited = [Collections.Generic.HashSet[int]]::new()
    $currentId = $ProcessId
    for ($depth = 0; $depth -lt 64; $depth++) {
        if ($currentId -eq $RootId) { return $true }
        if ($currentId -le 0 -or -not $visited.Add($currentId) -or -not $Parents.ContainsKey($currentId)) { return $false }
        $currentId = [int]$Parents[$currentId]
    }
    return $false
}

# One read-only sample per invocation. The caller supplies an outer timeout and
# persists stdout; this script neither activates windows nor changes settings.
# CommandLine is inspected only for these fixed switches and is never emitted.
$securitySwitches = @(
    'disable-web-security',
    'allow-file-access-from-files',
    'allow-universal-access-from-files',
    'disable-site-isolation-trials',
    'disable-origin-trial-controlled-features',
    'no-sandbox'
)
$sample = [ordered]@{
    schemaVersion = 1
    timestamp = [DateTime]::UtcNow.ToString('o')
    observerPid = $PID
    rootProcessId = $RootProcessId
    status = 'ok'
    processCount = 0
    truncated = $false
    processes = @()
    errors = @()
}

try {
    if (-not $IsWindows) { throw [PlatformNotSupportedException]::new('Windows-only telemetry') }
    $parents = @{}
    if ($RootProcessId -gt 0) {
        # Snapshot only numeric identities for ancestry. No other processes'
        # paths, command lines, or environments are inspected or emitted.
        foreach ($entry in @(Get-CimInstance -Query 'SELECT ProcessId,ParentProcessId FROM Win32_Process' -OperationTimeoutSec 3)) {
            $parents[[int]$entry.ProcessId] = [int]$entry.ParentProcessId
        }
    }
    $properties = 'ProcessId,ParentProcessId,SessionId,CreationDate,ExecutablePath,CommandLine'
    $processes = @(Get-CimInstance -Query "SELECT $properties FROM Win32_Process WHERE Name='msedgewebview2.exe'" -OperationTimeoutSec 3)
    $sample.processCount = $processes.Count
    $sample.truncated = $processes.Count -gt 128
    $versions = @{}
    $sample.processes = @($processes | Select-Object -First 128 | ForEach-Object {
        $item = $_
        $path = $item.ExecutablePath
        $version = @{ fileVersion = $null; productVersion = $null; errorType = $null }
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            if (-not $versions.ContainsKey($path)) {
                try {
                    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($path)
                    $versions[$path] = @{ fileVersion = $info.FileVersion; productVersion = $info.ProductVersion; errorType = $null }
                } catch {
                    # Exceptions can embed command lines or paths; retain only
                    # their type instead of formatting the exception message.
                    $versions[$path] = @{ fileVersion = $null; productVersion = $null; errorType = $_.Exception.GetType().FullName }
                }
            }
            $version = $versions[$path]
        }
        $hasCommandLine = -not [string]::IsNullOrWhiteSpace($item.CommandLine)
        $flags = [ordered]@{}
        foreach ($flag in $securitySwitches) {
            $flags[$flag] = if ($hasCommandLine) {
                $item.CommandLine -match ('(?:^|\s)"?--' + [regex]::Escape($flag) + '(?:=|\s|"|$)')
            } else { $null }
        }
        [ordered]@{
            pid = $item.ProcessId
            parentPid = $item.ParentProcessId
            belongsToRoot = Test-ProcessDescendant ([int]$item.ProcessId) $RootProcessId $parents
            sessionId = $item.SessionId
            createdAt = if ($item.CreationDate) { $item.CreationDate.ToUniversalTime().ToString('o') } else { $null }
            executablePath = $path
            fileVersion = $version.fileVersion
            productVersion = $version.productVersion
            versionErrorType = $version.errorType
            securityFlagsAvailable = $hasCommandLine
            securityFlags = $flags
        }
    })
} catch {
    $sample.status = 'unavailable'
    $sample.errors = @(@{
        type = $_.Exception.GetType().FullName
        hresult = $_.Exception.HResult
    })
}

$sample | ConvertTo-Json -Depth 8 -Compress
