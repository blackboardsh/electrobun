param(
    [Parameter(Mandatory=$true)][string]$CommandFile,
    [string]$WorkingDirectory = (Get-Location).Path,
    [ValidateRange(5,21600)][int]$TimeoutSeconds = 18000,
    [ValidateSet('x64','arm64')][string]$ExpectedArchitecture = 'x64',
    [string]$DiagnosticsDirectory
)
$ErrorActionPreference = 'Stop'
$report = [ordered]@{ schemaVersion = 1; status = 'infrastructure-failure'; startedAt = [DateTime]::UtcNow.ToString('o') }
$private = $null
$taskName = $null
$registered = $false
$job = $null
$readers = @{}
$exitCode = 125
$harness = $null
$attached = $false
$cleanupErrors = @()
function Read-CommandOutput {
    foreach ($name in @('stdout','stderr')) {
        if (-not $script:readers.ContainsKey($name) -and $script:private) {
            $path = Join-Path $script:private "$name.log"
            if (Test-Path -LiteralPath $path) {
                $script:readers[$name] = New-Object ElectrobunUtf8Tail($path)
            }
        }
        if ($script:readers.ContainsKey($name)) {
            $text = $script:readers[$name].ReadAvailable()
            if ($text.Length) {
                if ($name -eq 'stderr') { [Console]::Error.Write($text) } else { [Console]::Write($text) }
            }
        }
    }
}
try {
    $commandPath = (Resolve-Path -LiteralPath $CommandFile).Path
    $workingPath = (Resolve-Path -LiteralPath $WorkingDirectory).Path
    Add-Type -Path (Join-Path $PSScriptRoot 'native.cs')
    Add-Type -Path (Join-Path $PSScriptRoot 'job-native.cs')
    $nativeArchitecture = [NamespaceDesktopNative]::NativeArchitecture()
    if ($nativeArchitecture -ne $ExpectedArchitecture -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant() -ne $ExpectedArchitecture) { throw "Expected native $ExpectedArchitecture bridge process" }
    $caller = [Security.Principal.WindowsIdentity]::GetCurrent()
    $currentSession = (Get-Process -Id $PID).SessionId
    $sessions = @([NamespaceDesktopNative]::Sessions() | Where-Object { $_.Id -gt 0 -and $_.State -eq 0 -and -not [string]::IsNullOrWhiteSpace($_.User) })
    if (-not $sessions.Count) { throw 'No active logged-in desktop user is available' }
    $consoleSession = [NamespaceDesktopNative]::WTSGetActiveConsoleSessionId()
    $selected = $sessions | Sort-Object @{Expression={ $_.Id -ne $currentSession }}, @{Expression={ $_.Id -ne $consoleSession }}, Id | Select-Object -First 1
    $account = if ($selected.Domain) { "$($selected.Domain)\$($selected.User)" } else { $selected.User }
    $targetSid = (New-Object Security.Principal.NTAccount($account)).Translate([Security.Principal.SecurityIdentifier])
    $report.session = @{ caller = $caller.Name; callerSession = $currentSession; desktopUser = $account; desktopSession = $selected.Id }
    $nonce = [Guid]::NewGuid().ToString('N')
    $base = Join-Path $env:ProgramData 'Electrobun-CI-Bridge'
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    $private = Join-Path $base $nonce
    New-Item -ItemType Directory -Path $private | Out-Null
    # Remove inherited access BEFORE writing command/environment data. The
    # capsule is never below runner.temp or the uploaded diagnostic directory.
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', $caller.User.Value, $targetSid.Value) | Select-Object -Unique) {
        $securityId = New-Object Security.Principal.SecurityIdentifier($sid)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($securityId, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $private -AclObject $acl
    foreach ($name in @('native.cs','job-native.cs','run-command.ps1','execute-command.ps1')) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $private }
    $environment = @{}
    foreach ($entry in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) { $environment[$entry.Key] = [string]$entry.Value }
    $powershell = (Get-Process -Id $PID).Path
    $config = @{ nonce = $nonce; sessionId = $selected.Id; sameUser = $caller.User.Value -eq $targetSid.Value; expectedArchitecture = $ExpectedArchitecture; workingDirectory = $workingPath; commandFile = $commandPath; powershell = $powershell; environment = $environment }
    $configuration = Join-Path $private 'configuration.json'
    $config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configuration -Encoding UTF8
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + [ElectrobunInteractiveCommand]::Quote((Join-Path $private 'run-command.ps1')) + ' -Configuration ' + [ElectrobunInteractiveCommand]::Quote($configuration)
    $job = New-Object ElectrobunInteractiveJob
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    if ($currentSession -eq $selected.Id -and [Environment]::UserInteractive) {
        $report.launch = 'current-interactive-session'
        $harness = Start-Process -FilePath $powershell -ArgumentList $arguments -WorkingDirectory $private -PassThru
    } else {
        $report.launch = 'scheduled-task-interactive-token'
        $taskName = "ElectrobunCommand-$nonce"
        $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory $private
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Highest
        # Task Scheduler defaults to BelowNormal, which ordinary children
        # inherit. Match the Normal CPU priority of a standard Actions shell.
        $settings = New-ScheduledTaskSettingsSet -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings | Out-Null
        $registered = $true
        $scheduler = New-Object -ComObject 'Schedule.Service'
        $scheduler.Connect()
        $task = $scheduler.GetFolder('\').GetTask($taskName)
        $running = $task.RunEx($null, 4, $selected.Id, $null)
    }
    $helloPath = Join-Path $private 'hello.json'
    $handshakeDeadline = (Get-Date).AddSeconds([Math]::Min(45, $TimeoutSeconds))
    while (-not (Test-Path -LiteralPath $helloPath)) {
        if ((Get-Date) -gt $handshakeDeadline) { throw 'Interactive harness did not start before the handshake deadline' }
        if ($harness -and $harness.HasExited) { throw 'Interactive harness exited before its handshake' }
        Start-Sleep -Milliseconds 100
    }
    $hello = Get-Content -LiteralPath $helloPath -Raw | ConvertFrom-Json
    if ($hello.nonce -ne $nonce -or $hello.sessionId -ne $selected.Id -or $hello.pid -eq $PID) { throw 'Interactive harness handshake does not match the request' }
    $job.Attach([int]$hello.pid, [int]$hello.sessionId, [long]$hello.createdFiletime)
    $attached = $true
    $hello | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $private 'ack.pending') -Encoding UTF8
    Move-Item -LiteralPath (Join-Path $private 'ack.pending') -Destination (Join-Path $private 'ack.json')
    $resultPath = Join-Path $private 'result.json'
    while (-not (Test-Path -LiteralPath $resultPath)) {
        Read-CommandOutput
        if ((Get-Date) -gt $deadline) { $exitCode = 124; $report.status = 'timed-out'; throw 'Interactive command exceeded its deadline' }
        if (-not $job.IsHarnessAlive) {
            # The atomic result can appear between the loop condition and the
            # process liveness check. A completed command must retain its code.
            if (Test-Path -LiteralPath $resultPath) { break }
            throw 'Interactive harness exited without a completion result'
        }
        Start-Sleep -Milliseconds 100
    }
    $child = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
    if ($child.nonce -ne $nonce -or -not $child.completed) { throw "Interactive harness did not complete the command: $($child.error)" }
    $exitCode = [int]$child.exitCode
    $report.command = $child
    $report.status = if ($exitCode -eq 0) { 'passed' } else { 'command-failed' }
} catch {
    $report.error = $_.Exception.Message
    if ($registered) {
        try { $report.taskInfo = Get-ScheduledTaskInfo -TaskName $taskName | Select-Object LastRunTime, LastTaskResult } catch {}
    }
    Write-Host "Interactive command bridge: $($_.Exception.Message)"
} finally {
    # Closing the parent's job handle also handles abrupt parent-process death.
    # Independent scheduled-task handoffs remain owned by the suite's fixtures.
    if ($job) { try { $job.Dispose() } catch { $cleanupErrors += 'job-dispose' } }
    if ($registered) {
        try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop } catch { $cleanupErrors += 'scheduled-task-cleanup' }
    }
    if ($harness -and -not $attached -and -not $harness.HasExited) { try { $harness.Kill() } catch { $cleanupErrors += 'unassigned-harness-cleanup' } }
    try {
        $drainDeadline = [DateTime]::UtcNow.AddSeconds(5)
        do {
            Read-CommandOutput
            $remainingOutput = @($readers.Values | Where-Object { $_.HasAvailableData }).Count -gt 0
        } while ($remainingOutput -and [DateTime]::UtcNow -lt $drainDeadline)
        if ($remainingOutput) { $cleanupErrors += 'output-drain-limit' }
    } catch { $cleanupErrors += 'output-drain' }
    foreach ($reader in $readers.Values) { $reader.Dispose() }
    if ($private) {
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            try { Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction Stop; break } catch {
                if ($attempt -eq 19) { $cleanupErrors += 'private-capsule-cleanup' } else { Start-Sleep -Milliseconds 100 }
            }
        }
    }
    $report.cleanupErrors = $cleanupErrors
    if ($cleanupErrors.Count -and $exitCode -eq 0) { $exitCode = 125; $report.status = 'cleanup-failed' }
    $report.exitCode = $exitCode
    $report.finishedAt = [DateTime]::UtcNow.ToString('o')
    if ($DiagnosticsDirectory) {
        New-Item -ItemType Directory -Path $DiagnosticsDirectory -Force | Out-Null
        $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $DiagnosticsDirectory "bridge-$([Guid]::NewGuid().ToString('N')).json") -Encoding UTF8
    }
    Write-Host "Interactive command finished: $($report.status), exit $exitCode"
}
exit $exitCode
