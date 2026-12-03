param(
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [ValidateSet('x64','arm64')][string]$ExpectedArchitecture = 'x64',
    [ValidateRange(30,300)][int]$TimeoutSeconds = 120
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$output = (Resolve-Path -LiteralPath $OutputDirectory).Path
$report = [ordered]@{ schemaVersion = 1; status = 'failed'; startedAt = [DateTime]::UtcNow.ToString('o') }
$taskName = $null
$registered = $false
$exitCode = 1
try {
    Add-Type -Path (Join-Path $PSScriptRoot 'native.cs')
    $currentSession = (Get-Process -Id $PID).SessionId
    $report.current = [ordered]@{
        runnerName = $env:RUNNER_NAME
        machineName = $env:COMPUTERNAME
        nativeArchitecture = [NamespaceDesktopNative]::NativeArchitecture()
        processArchitecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()
        user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        sessionId = $currentSession
        interactive = [Environment]::UserInteractive
        windowStation = [NamespaceDesktopNative]::WindowStation()
        threadDesktop = [NamespaceDesktopNative]::ThreadDesktop()
        inputDesktop = [NamespaceDesktopNative]::InputDesktop()
        consoleSessionId = [NamespaceDesktopNative]::WTSGetActiveConsoleSessionId()
    }
    $report.operatingSystem = Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, OSArchitecture
    # Only inspect the non-secret enablement flag, never logon credentials.
    $report.autoAdminLogon = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name AutoAdminLogon -ErrorAction SilentlyContinue).AutoAdminLogon
    $report.sessions = @([NamespaceDesktopNative]::Sessions())
    $report.explorer = @(Get-Process -Name explorer -ErrorAction SilentlyContinue | ForEach-Object { @{ pid = $_.Id; sessionId = $_.SessionId } })
    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $output 'sessions.json') -Encoding UTF8
    Write-Host ($report | ConvertTo-Json -Depth 8)
    if ($report.current.nativeArchitecture -ne $ExpectedArchitecture -or $report.current.processArchitecture.ToLowerInvariant() -ne $ExpectedArchitecture) {
        throw "Expected native $ExpectedArchitecture OS and PowerShell, found $($report.current.nativeArchitecture)/$($report.current.processArchitecture)"
    }

    # State 0 is WTSActive. A scheduled task cannot create a logged-in desktop.
    $candidates = @($report.sessions | Where-Object { $_.Id -gt 0 -and $_.State -eq 0 -and -not [string]::IsNullOrWhiteSpace($_.User) })
    if ($candidates.Count -eq 0) { throw 'No active logged-in Windows user session exists; an interactive task cannot supply one.' }
    $selected = $candidates | Sort-Object @{Expression={ $_.Id -ne $currentSession }}, @{Expression={ $_.Id -ne $report.current.consoleSessionId }}, Id | Select-Object -First 1
    $account = if ([string]::IsNullOrWhiteSpace($selected.Domain)) { $selected.User } else { "$($selected.Domain)\$($selected.User)" }
    $report.selected = @{ sessionId = $selected.Id; user = $account; station = $selected.Station }
    $nonce = [Guid]::NewGuid().ToString('N')
    $childDirectory = Join-Path $output $nonce
    New-Item -ItemType Directory -Path $childDirectory | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'native.cs') -Destination $childDirectory
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'interactive-probe.ps1') -Destination $childDirectory
    $configuration = Join-Path $childDirectory 'configuration.json'
    @{
        nonce = $nonce
        sessionId = $selected.Id
        workingDirectory = $childDirectory
        environment = @{ CI = 'true'; ELECTROBUN_NAMESPACE_PROBE_NONCE = $nonce }
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configuration -Encoding UTF8
    # Grant only the selected user access to this disposable probe directory.
    $identity = New-Object Security.Principal.NTAccount($account)
    $sid = $identity.Translate([Security.Principal.SecurityIdentifier])
    $acl = Get-Acl -LiteralPath $childDirectory
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $childDirectory -AclObject $acl

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $childScript = Join-Path $childDirectory 'interactive-probe.ps1'
    $arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -STA -File `"$childScript`" -Configuration `"$configuration`""
    if ($currentSession -eq $selected.Id -and [Environment]::UserInteractive) {
        $report.launch = 'current-interactive-session'
        $process = Start-Process -FilePath $powershell -ArgumentList $arguments -PassThru
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { $process.Kill(); throw 'Interactive child exceeded the probe deadline' }
        $report.childProcessExitCode = $process.ExitCode
    } else {
        $report.launch = 'scheduled-task-interactive-token'
        $taskName = "ElectrobunNamespaceProbe-$nonce"
        $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory $childDirectory
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings | Out-Null
        $registered = $true
        $scheduler = New-Object -ComObject 'Schedule.Service'
        $scheduler.Connect()
        $task = $scheduler.GetFolder('\').GetTask($taskName)
        # TASK_RUN_USE_SESSION_ID selects the logged-in session explicitly.
        $running = $task.RunEx($null, 4, $selected.Id, $null)
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $resultPath = Join-Path $childDirectory 'interactive-result.json'
        while (-not (Test-Path -LiteralPath $resultPath)) {
            if ((Get-Date) -gt $deadline) { throw 'Interactive task produced no completion result before the deadline' }
            Start-Sleep -Milliseconds 250
        }
        while ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running') {
            if ((Get-Date) -gt $deadline) { throw 'Interactive task did not terminate after producing its result' }
            Start-Sleep -Milliseconds 100
        }
        $info = Get-ScheduledTaskInfo -TaskName $taskName
        $report.childProcessExitCode = $info.LastTaskResult
    }
    $report.child = Get-Content -LiteralPath (Join-Path $childDirectory 'interactive-result.json') -Raw | ConvertFrom-Json
    if ($report.child.nonce -ne $nonce) { throw 'Interactive result belongs to another invocation' }
    if ($report.childProcessExitCode -ne 0 -or $report.child.exitCode -ne 0 -or $report.child.status -ne 'passed') { throw 'Interactive GUI probe failed; see child result and transcript' }
    $report.status = 'passed'
    $exitCode = 0
} catch {
    $report.error = $_.Exception.Message
    if ($registered) {
        try { $report.taskInfo = Get-ScheduledTaskInfo -TaskName $taskName | Select-Object LastRunTime, LastTaskResult, NextRunTime } catch {}
    }
    Write-Host "Namespace Windows desktop probe failed: $($_.Exception.Message)"
} finally {
    if ($registered) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    $report.finishedAt = [DateTime]::UtcNow.ToString('o')
    $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $output 'result.json') -Encoding UTF8
    Write-Host ($report | ConvertTo-Json -Depth 10)
}
exit $exitCode
