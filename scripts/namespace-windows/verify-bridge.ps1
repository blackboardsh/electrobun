param(
    [string]$BridgePath = (Join-Path $PSScriptRoot 'invoke-interactive.ps1'),
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'The interactive bridge smoke checks must run on Windows.'
}
$bridge = (Resolve-Path -LiteralPath $BridgePath).Path
$powershell = (Get-Process -Id $PID).Path
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$temporaryBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
if (-not $OutputDirectory) { $OutputDirectory = $temporaryBase }
$verificationDirectory = Join-Path $OutputDirectory ('electrobun-bridge-verification-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $verificationDirectory -Force | Out-Null
$verificationDirectory = (Resolve-Path -LiteralPath $verificationDirectory).Path
$checks = [Collections.Generic.List[object]]::new()
$scheduling = @()

function Assert-BridgeCheck([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Write-Utf8File([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, $script:utf8)
}

function New-CaseDirectory([string]$Name) {
    $directory = Join-Path $script:verificationDirectory $Name
    New-Item -ItemType Directory -Path $directory | Out-Null
    return $directory
}

function Invoke-BridgeCase {
    param(
        [string]$Directory,
        [string]$Body,
        [int]$TimeoutSeconds = 60,
        [hashtable]$Environment = @{},
        [scriptblock]$ObserveOutput,
        [switch]$UseDefaultWorkingDirectory
    )
    $commandFile = Join-Path $Directory 'command.ps1'
    Write-Utf8File $commandFile $Body
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $script:powershell
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $script:utf8
    $start.StandardErrorEncoding = $script:utf8
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:bridge, '-CommandFile', $commandFile, '-TimeoutSeconds', [string]$TimeoutSeconds, '-DiagnosticsDirectory', (Join-Path $Directory 'diagnostics'))) {
        $start.ArgumentList.Add($argument)
    }
    if (-not $UseDefaultWorkingDirectory) {
        $start.ArgumentList.Add('-WorkingDirectory')
        $start.ArgumentList.Add($Directory)
    }
    # Never write test output to the workflow's real command files. The bridge
    # owns any private environment snapshot it needs to cross the session boundary.
    foreach ($name in @('GITHUB_OUTPUT', 'GITHUB_ENV', 'GITHUB_PATH', 'GITHUB_STEP_SUMMARY')) {
        $file = Join-Path $Directory ($name.ToLowerInvariant() + '.txt')
        Write-Utf8File $file ''
        $start.Environment[$name] = $file
    }
    foreach ($entry in $Environment.GetEnumerator()) { $start.Environment[$entry.Key] = [string]$entry.Value }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $state = @{
        Process = $process
        Stdout = [Text.StringBuilder]::new()
        Stderr = [Text.StringBuilder]::new()
        Directory = $Directory
        Acknowledged = $false
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $started = $false
    try {
        $started = $process.Start()
        if (-not $started) { throw 'The bridge subprocess did not start.' }
        # One asynchronous read per stream avoids pipe deadlocks. Drain both
        # streams through EOF even after the process has exited.
        $stdoutRead = $process.StandardOutput.ReadLineAsync()
        $stderrRead = $process.StandardError.ReadLineAsync()
        while ($stdoutRead -or $stderrRead -or -not $process.HasExited) {
            if ($watch.Elapsed.TotalSeconds -gt ($TimeoutSeconds + 45)) {
                throw 'The bridge exceeded the independent smoke-harness deadline.'
            }
            foreach ($streamName in @('stdout', 'stderr')) {
                $read = if ($streamName -eq 'stdout') { $stdoutRead } else { $stderrRead }
                if ($read -and $read.IsCompleted) {
                    $line = $read.GetAwaiter().GetResult()
                    if ($null -eq $line) {
                        if ($streamName -eq 'stdout') { $stdoutRead = $null } else { $stderrRead = $null }
                    } elseif ($streamName -eq 'stdout') {
                        [void]$state.Stdout.AppendLine($line)
                        [Console]::Out.WriteLine($line)
                        $stdoutRead = $process.StandardOutput.ReadLineAsync()
                    } else {
                        [void]$state.Stderr.AppendLine($line)
                        [Console]::Error.WriteLine($line)
                        $stderrRead = $process.StandardError.ReadLineAsync()
                    }
                }
            }
            if ($ObserveOutput) { & $ObserveOutput $state }
            Start-Sleep -Milliseconds 20
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = $state.Stdout.ToString()
            Stderr = $state.Stderr.ToString()
            Acknowledged = $state.Acknowledged
            DurationSeconds = [Math]::Round($watch.Elapsed.TotalSeconds, 3)
        }
    } finally {
        if ($started -and -not $process.HasExited) {
            # Only terminate the subprocess this invocation created and its
            # ordinary descendants; never find/kill processes by image name.
            $process.Kill($true)
            [void]$process.WaitForExit(10000)
        }
        Write-Utf8File (Join-Path $Directory 'stdout.log') $state.Stdout.ToString()
        Write-Utf8File (Join-Path $Directory 'stderr.log') $state.Stderr.ToString()
        $process.Dispose()
    }
}

function Invoke-Check([string]$Name, [scriptblock]$Body) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $record = [ordered]@{ name = $Name; status = 'failed' }
    try {
        & $Body
        $record.status = 'passed'
        Write-Host "PASS: $Name"
    } catch {
        $record.error = $_.Exception.Message
        [Console]::Error.WriteLine("FAIL: ${Name}: $($_.Exception.Message)")
    } finally {
        $record.durationSeconds = [Math]::Round($watch.Elapsed.TotalSeconds, 3)
        $script:checks.Add([pscustomobject]$record)
    }
}

function Get-RecordedChild([object]$Receipt) {
    $candidate = Get-Process -Id ([int]$Receipt.processId) -ErrorAction SilentlyContinue
    if (-not $candidate) { return $null }
    try {
        if ($candidate.StartTime.ToUniversalTime().Ticks -ne [long]$Receipt.startTimeUtcTicks) {
            $candidate.Dispose()
            return $null
        }
        if ($candidate.HasExited) { $candidate.Dispose(); return $null }
        return $candidate
    } catch {
        $candidate.Dispose()
        # A process can disappear between the lookup and the start-time read.
        if (-not (Get-Process -Id ([int]$Receipt.processId) -ErrorAction SilentlyContinue)) { return $null }
        throw
    }
}

Invoke-Check 'normal-process-priority' {
    $directory = New-CaseDirectory 'normal-process-priority'
    $body = @'
param([switch]$Child)
$ErrorActionPreference = 'Stop'
$self = Get-Process -Id $PID
$role = if ($Child) { 'ordinary-child' } else { 'command' }
$receipt = @{
    role = $role
    processId = $PID
    priorityClass = $self.PriorityClass.ToString()
    basePriority = $self.BasePriority
    processorAffinity = ('0x{0:x}' -f $self.ProcessorAffinity.ToInt64())
    logicalProcessorCount = [Environment]::ProcessorCount
}
$path = Join-Path (Get-Location).Path ($role + '-priority.json')
[IO.File]::WriteAllText($path, ($receipt | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
if ($Child) { exit 0 }
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $self.Path
$start.WorkingDirectory = (Get-Location).Path
$start.UseShellExecute = $false
foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, '-Child')) { $start.ArgumentList.Add($argument) }
$ordinaryChild = [Diagnostics.Process]::Start($start)
if (-not $ordinaryChild) { throw 'Priority verification child did not start.' }
try {
    if (-not $ordinaryChild.WaitForExit(10000)) { throw 'Priority verification child did not finish.' }
    if ($ordinaryChild.ExitCode -ne 0) { throw "Priority verification child exited $($ordinaryChild.ExitCode)." }
} finally {
    if (-not $ordinaryChild.HasExited) { $ordinaryChild.Kill($true); [void]$ordinaryChild.WaitForExit(10000) }
    $ordinaryChild.Dispose()
}
'@
    $result = Invoke-BridgeCase -Directory $directory -Body $body
    Assert-BridgeCheck ($result.ExitCode -eq 0) "Priority workload exited $($result.ExitCode)."
    $script:scheduling = @(foreach ($role in @('command', 'ordinary-child')) {
        Get-Content -LiteralPath (Join-Path $directory ($role + '-priority.json')) -Raw | ConvertFrom-Json
    })
    foreach ($receipt in $script:scheduling) {
        Write-Host "Scheduling: $($receipt.role) PID $($receipt.processId), class $($receipt.priorityClass), base $($receipt.basePriority), affinity $($receipt.processorAffinity)"
        Assert-BridgeCheck ($receipt.priorityClass -eq 'Normal') "$($receipt.role) priority was $($receipt.priorityClass), expected Normal."
        Assert-BridgeCheck ($receipt.basePriority -eq 8) "$($receipt.role) base priority was $($receipt.basePriority), expected 8."
    }
}

Invoke-Check 'exact-nonzero-exit' {
    $directory = New-CaseDirectory 'exact-nonzero-exit'
    $result = Invoke-BridgeCase -Directory $directory -Body 'exit 37'
    Assert-BridgeCheck ($result.ExitCode -eq 37) "Expected exit 37, received $($result.ExitCode)."
}

Invoke-Check 'thrown-error' {
    $directory = New-CaseDirectory 'thrown-error'
    $result = Invoke-BridgeCase -Directory $directory -Body "throw 'bridge-expected-throw-failure'"
    Assert-BridgeCheck ($result.ExitCode -eq 1) "Expected throw to exit 1, received $($result.ExitCode)."
    Assert-BridgeCheck ($result.Stderr.Contains('bridge-expected-throw-failure')) 'The thrown error did not reach stderr.'
}

Invoke-Check 'live-unicode-streams' {
    $directory = New-CaseDirectory 'live-unicode-streams'
    $body = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Out.WriteLine('bridge-stdout-café-東京-🙂')
[Console]::Out.Flush()
[Console]::Error.WriteLine('bridge-stderr-naïve-京都-🚀')
[Console]::Error.Flush()
$deadline = [DateTime]::UtcNow.AddSeconds(25)
while (-not (Test-Path -LiteralPath (Join-Path (Get-Location).Path 'streams-ack.txt'))) {
    if ([DateTime]::UtcNow -gt $deadline) { throw 'The parent did not receive both streams while the workload was alive.' }
    Start-Sleep -Milliseconds 50
}
[Console]::Out.WriteLine('bridge-streams-acknowledged')
'@
    $result = Invoke-BridgeCase -Directory $directory -Body $body -ObserveOutput {
        param($state)
        if (-not $state.Acknowledged -and $state.Stdout.ToString().Contains('bridge-stdout-café-東京-🙂') -and $state.Stderr.ToString().Contains('bridge-stderr-naïve-京都-🚀')) {
            Assert-BridgeCheck (-not $state.Process.HasExited) 'Both stream markers arrived only after bridge exit.'
            Write-Utf8File (Join-Path $state.Directory 'streams-ack.txt') 'received-live'
            $state.Acknowledged = $true
        }
    }
    Assert-BridgeCheck ($result.ExitCode -eq 0) "Streaming workload exited $($result.ExitCode)."
    Assert-BridgeCheck $result.Acknowledged 'The Unicode stdout/stderr handshake was not acknowledged.'
    Assert-BridgeCheck ($result.Stdout.Contains('bridge-streams-acknowledged')) 'The workload did not receive the streaming acknowledgement.'
}

Invoke-Check 'environment-cwd-and-github-files' {
    # Spaces and Unicode also exercise argument/path transport. Omit the bridge's
    # WorkingDirectory argument here to check its documented current-dir default.
    $directory = New-CaseDirectory 'context space café'
    $nonce = [Guid]::NewGuid().ToString('N')
    $body = @'
$ErrorActionPreference = 'Stop'
if ($env:ELECTROBUN_BRIDGE_VERIFY_VALUE -ne ('context-東京-' + $env:ELECTROBUN_BRIDGE_VERIFY_NONCE)) { throw 'Environment value was not transferred.' }
if (-not [string]::Equals((Get-Location).Path, $env:ELECTROBUN_BRIDGE_VERIFY_CWD, [StringComparison]::OrdinalIgnoreCase)) { throw 'Working directory was not transferred.' }
if (-not [string]::Equals([Environment]::CurrentDirectory, $env:ELECTROBUN_BRIDGE_VERIFY_CWD, [StringComparison]::OrdinalIgnoreCase)) { throw 'Native working directory was not transferred.' }
if (-not [string]::Equals($PSScriptRoot, $env:ELECTROBUN_BRIDGE_VERIFY_CWD, [StringComparison]::OrdinalIgnoreCase)) { throw 'The original command script root changed across the bridge.' }
if (-not [string]::Equals($PSCommandPath, $env:ELECTROBUN_BRIDGE_VERIFY_COMMAND, [StringComparison]::OrdinalIgnoreCase)) { throw 'The original command script path changed across the bridge.' }
$encoding = [Text.UTF8Encoding]::new($false)
[IO.File]::AppendAllText($env:GITHUB_OUTPUT, ('bridge_output=東京-' + $env:ELECTROBUN_BRIDGE_VERIFY_NONCE + "`n"), $encoding)
[IO.File]::AppendAllText($env:GITHUB_ENV, "BRIDGE_VERIFY_ENV=synthetic`n", $encoding)
[IO.File]::AppendAllText($env:GITHUB_PATH, ((Get-Location).Path + "`n"), $encoding)
[IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, "bridge verification summary`n", $encoding)
'@
    $result = Invoke-BridgeCase -Directory $directory -Body $body -UseDefaultWorkingDirectory -Environment @{
        ELECTROBUN_BRIDGE_VERIFY_VALUE = "context-東京-$nonce"
        ELECTROBUN_BRIDGE_VERIFY_NONCE = $nonce
        ELECTROBUN_BRIDGE_VERIFY_CWD = $directory
        ELECTROBUN_BRIDGE_VERIFY_COMMAND = (Join-Path $directory 'command.ps1')
    }
    Assert-BridgeCheck ($result.ExitCode -eq 0) "Context workload exited $($result.ExitCode)."
    foreach ($entry in @{
        github_output = "bridge_output=東京-$nonce`n"
        github_env = "BRIDGE_VERIFY_ENV=synthetic`n"
        github_path = "$directory`n"
        github_step_summary = "bridge verification summary`n"
    }.GetEnumerator()) {
        $actual = [IO.File]::ReadAllText((Join-Path $directory ($entry.Key + '.txt')), $utf8)
        Assert-BridgeCheck ($actual -ceq $entry.Value) "The synthetic $($entry.Key) file was not propagated exactly."
    }
}

Invoke-Check 'timeout-cleans-ordinary-child' {
    $directory = New-CaseDirectory 'timeout-cleans-ordinary-child'
    $receiptPath = Join-Path $directory 'child.json'
    $childFile = Join-Path $directory 'sleeping-child.ps1'
    $nonce = [Guid]::NewGuid().ToString('N')
    Write-Utf8File $childFile @'
$ErrorActionPreference = 'Stop'
$self = Get-Process -Id $PID
$receipt = @{ nonce = $env:ELECTROBUN_BRIDGE_VERIFY_NONCE; processId = $PID; startTimeUtcTicks = [string]$self.StartTime.ToUniversalTime().Ticks }
$pending = $env:ELECTROBUN_BRIDGE_VERIFY_RECEIPT + '.pending'
[IO.File]::WriteAllText($pending, ($receipt | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
Move-Item -LiteralPath $pending -Destination $env:ELECTROBUN_BRIDGE_VERIFY_RECEIPT
Start-Sleep -Seconds 180
'@
    $body = @'
$ErrorActionPreference = 'Stop'
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = (Get-Process -Id $PID).Path
$start.UseShellExecute = $false
foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $env:ELECTROBUN_BRIDGE_VERIFY_CHILD)) { $start.ArgumentList.Add($argument) }
$ordinaryChild = [Diagnostics.Process]::Start($start)
if (-not $ordinaryChild) { throw 'Ordinary child did not start.' }
# Keep the payload and its ordinary descendant alive beyond the bridge deadline.
Start-Sleep -Seconds 180
'@
    $receipt = $null
    try {
        $result = Invoke-BridgeCase -Directory $directory -Body $body -TimeoutSeconds 30 -Environment @{
            ELECTROBUN_BRIDGE_VERIFY_NONCE = $nonce
            ELECTROBUN_BRIDGE_VERIFY_RECEIPT = $receiptPath
            ELECTROBUN_BRIDGE_VERIFY_CHILD = $childFile
        }
        Assert-BridgeCheck ($result.ExitCode -eq 124) "Expected timeout exit 124, received $($result.ExitCode)."
        Assert-BridgeCheck (Test-Path -LiteralPath $receiptPath) 'The ordinary child never produced its identity receipt.'
        $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
        Assert-BridgeCheck ($receipt.nonce -ceq $nonce) 'Child identity receipt belongs to another invocation.'
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $remaining = Get-RecordedChild $receipt
            if (-not $remaining) { break }
            $remaining.Dispose()
            Start-Sleep -Milliseconds 100
        } while ([DateTime]::UtcNow -lt $deadline)
        $remaining = Get-RecordedChild $receipt
        if ($remaining) {
            $remaining.Dispose()
            throw 'The bridge returned from timeout with its ordinary child still alive.'
        }
    } finally {
        # A failing cleanup check must not leave its own sleeper behind. Require
        # both the unique receipt nonce and the exact PID/start-time identity.
        if (-not $receipt -and (Test-Path -LiteralPath $receiptPath)) {
            $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
        }
        if ($receipt -and $receipt.nonce -ceq $nonce) {
            $remaining = Get-RecordedChild $receipt
            if ($remaining) {
                try { $remaining.Kill(); [void]$remaining.WaitForExit(10000) } finally { $remaining.Dispose() }
            }
        }
    }
}

$failed = @($checks | Where-Object status -ne 'passed')
$hostInformation = [ordered]@{ processLogicalProcessorCount = [Environment]::ProcessorCount }
try {
    $computer = Get-CimInstance -ClassName Win32_ComputerSystem -Property NumberOfLogicalProcessors, TotalPhysicalMemory -OperationTimeoutSec 10 -ErrorAction Stop
    $hostInformation.logicalProcessorCount = $computer.NumberOfLogicalProcessors
    $hostInformation.totalPhysicalMemoryBytes = [string]$computer.TotalPhysicalMemory
} catch {
    # Host capacity is diagnostic only; it does not change bridge assertions.
    $hostInformation.error = $_.Exception.Message
}
$report = [ordered]@{
    schemaVersion = 1
    status = if ($failed.Count) { 'failed' } else { 'passed' }
    checks = @($checks)
    scheduling = $scheduling
    hostInformation = $hostInformation
}
Write-Utf8File (Join-Path $verificationDirectory 'summary.json') ($report | ConvertTo-Json -Depth 6)
Write-Host "Bridge smoke checks: $($checks.Count - $failed.Count)/$($checks.Count) passed. Evidence: $verificationDirectory"
if ($failed.Count) { exit 1 }
exit 0
