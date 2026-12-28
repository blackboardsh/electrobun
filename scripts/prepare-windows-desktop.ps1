# Runs inside the job's desktop session. Never change a developer's desktop
# or an arbitrary self-hosted runner. The workflow opts in by image/profile.
$ErrorActionPreference = 'Stop'
$profileName = $env:ELECTROBUN_DISPOSABLE_WINDOWS_DESKTOP
$bridged = $env:ELECTROBUN_WINDOWS_DESKTOP_BRIDGE -eq '1'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows' -or
    -not (($profileName -eq 'github' -and -not $bridged) -or
          ($profileName -eq 'namespace' -and $bridged))) {
  throw 'Desktop setup requires an approved disposable Windows Actions runner.'
}

# Windows ARM images can leave first-sign-in privacy setup covering
# all app windows and blocking Shell_NotifyIcon, even with Explorer
# running. Suppress that experience on this disposable CI machine.
# https://learn.microsoft.com/windows/client-management/mdm/policy-csp-privacy#disableprivacyexperience
foreach ($root in @('HKLM:', 'HKCU:')) {
  $policy = "$root\SOFTWARE\Policies\Microsoft\Windows\OOBE"
  New-Item -Path $policy -Force | Out-Null
  New-ItemProperty -Path $policy -Name DisablePrivacyExperience -Value 1 -PropertyType DWord -Force | Out-Null
}
$runnerSession = (Get-Process -Id $PID).SessionId
$setupProcesses = Get-Process -Name UserOOBEBroker,CloudExperienceHostBroker,WWAHost -ErrorAction SilentlyContinue | Where-Object SessionId -eq $runnerSession
if ($setupProcesses) {
  $setupProcesses | Stop-Process -Force
  Start-Sleep -Seconds 3
}
# First-login setup can leave a Start menu flyout covering the apps.
Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Seconds 1
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DesktopShell {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern IntPtr FindWindow(string className, string title);
}
'@
Write-Host "Runner session: $((Get-Process -Id $PID).SessionId)"
if ([DesktopShell]::FindWindow('Shell_TrayWnd', $null) -eq [IntPtr]::Zero) {
  Write-Host 'Starting Explorer for notification-area tests.'
  Start-Process "$env:WINDIR\explorer.exe"
}
$deadline = (Get-Date).AddSeconds(30)
while ([DesktopShell]::FindWindow('Shell_TrayWnd', $null) -eq [IntPtr]::Zero) {
  if ((Get-Date) -gt $deadline) {
    throw 'Windows shell notification area is unavailable in the runner session.'
  }
  Start-Sleep -Milliseconds 500
}
Write-Host 'Windows shell notification area is ready.'
