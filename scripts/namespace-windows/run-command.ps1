param([Parameter(Mandatory=$true)][string]$Configuration)
$ErrorActionPreference = 'Stop'
$config = Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
$private = Split-Path -Parent $Configuration
$process = Get-Process -Id $PID
$hello = @{ nonce = $config.nonce; pid = $PID; sessionId = $process.SessionId; createdFiletime = $process.StartTime.ToUniversalTime().ToFileTimeUtc() }
$result = [ordered]@{ nonce = $config.nonce; completed = $false; exitCode = 125 }
function Write-AtomicJson($Value, [string]$Name) {
    $pending = Join-Path $private "$Name.pending"
    $Value | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $pending -Encoding UTF8
    Move-Item -LiteralPath $pending -Destination (Join-Path $private $Name) -Force
}
try {
    # No Add-Type or external process may run before parent job assignment.
    Write-AtomicJson $hello 'hello.json'
    $deadline = (Get-Date).AddSeconds(45)
    $ackPath = Join-Path $private 'ack.json'
    while (-not (Test-Path -LiteralPath $ackPath)) {
        if ((Get-Date) -gt $deadline) { throw 'Parent did not acknowledge process containment' }
        Start-Sleep -Milliseconds 100
    }
    $ack = Get-Content -LiteralPath $ackPath -Raw | ConvertFrom-Json
    if ($ack.nonce -ne $hello.nonce -or $ack.pid -ne $PID -or $ack.sessionId -ne $hello.sessionId -or $ack.createdFiletime -ne $hello.createdFiletime) { throw 'Parent acknowledgement did not match this process' }
    Add-Type -Path (Join-Path $private 'native.cs')
    Add-Type -Path (Join-Path $private 'job-native.cs')
    if ($hello.sessionId -eq 0 -or $hello.sessionId -ne $config.sessionId -or -not [Environment]::UserInteractive) { throw 'Command harness is not in the selected interactive session' }
    if ([NamespaceDesktopNative]::WindowStation() -ne 'WinSta0' -or [NamespaceDesktopNative]::InputDesktop() -ne 'Default') { throw 'Command harness lacks an unlocked default interactive desktop' }
    if ([NamespaceDesktopNative]::NativeArchitecture() -ne $config.expectedArchitecture) { throw 'Native command architecture changed across session handoff' }

    $originalUserTemp = $env:TEMP
    if ($config.sameUser -and -not [string]::IsNullOrWhiteSpace($config.environment.ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP)) {
        $originalUserTemp = $config.environment.ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP
    }
    # These values must describe the actual authenticated desktop user. All
    # workflow/toolchain/command-file variables otherwise retain their values.
    $identityVariables = @('USERPROFILE','HOMEDRIVE','HOMEPATH','HOME','USERNAME','USERDOMAIN','USERDOMAIN_ROAMINGPROFILE','APPDATA','LOCALAPPDATA','SESSIONNAME','ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP')
    foreach ($entry in $config.environment.PSObject.Properties) {
        if ($identityVariables -notcontains $entry.Name) { [Environment]::SetEnvironmentVariable($entry.Name, [string]$entry.Value, 'Process') }
    }
    $env:ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP = $originalUserTemp
    Set-Location -LiteralPath $config.workingDirectory
    [Environment]::CurrentDirectory = $config.workingDirectory
    $result.context = @{
        user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        sessionId = $hello.sessionId
        nativeArchitecture = [NamespaceDesktopNative]::NativeArchitecture()
        workingDirectory = (Get-Location).Path
        originalUserTemp = $originalUserTemp
    }
    $commandPid = 0
    # Execute the original file so PSScriptRoot/PSCommandPath and relative
    # script resources retain their normal PowerShell meanings.
    $arguments = @('-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',(Join-Path $private 'execute-command.ps1'),'-CommandFile',$config.commandFile)
    $result.exitCode = [ElectrobunInteractiveCommand]::Run($config.powershell, $arguments, $config.workingDirectory, (Join-Path $private 'stdout.log'), (Join-Path $private 'stderr.log'), [ref]$commandPid)
    $result.commandPid = $commandPid
    $result.completed = $true
} catch {
    # No environment or command text is included in diagnostic results.
    $result.error = $_.Exception.Message
} finally {
    Write-AtomicJson $result 'result.json'
}
exit $result.exitCode
