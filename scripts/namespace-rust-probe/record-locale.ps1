param([Parameter(Mandatory=$true)][string]$OutputFile)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:CI -ne 'true') { throw 'Locale observation is restricted to Windows CI' }
if (-not ('ElectrobunArchiveLocaleProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class ElectrobunArchiveLocaleProbe {
    [DllImport("kernel32.dll")] public static extern uint GetACP();
    [DllImport("kernel32.dll")] public static extern uint GetOEMCP();
    [DllImport("kernel32.dll")] public static extern uint GetConsoleCP();
    [DllImport("kernel32.dll")] public static extern uint GetConsoleOutputCP();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] public static extern int GetSystemDefaultLocaleName(StringBuilder name, int length);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] public static extern int GetUserDefaultLocaleName(StringBuilder name, int length);
}
'@
}
$systemLocale = [Text.StringBuilder]::new(85)
$userLocale = [Text.StringBuilder]::new(85)
$systemStatus = [ElectrobunArchiveLocaleProbe]::GetSystemDefaultLocaleName($systemLocale, 85)
$userStatus = [ElectrobunArchiveLocaleProbe]::GetUserDefaultLocaleName($userLocale, 85)
$current = Get-Process -Id $PID
$localeEnvironment = @{}
foreach ($name in @('LANG','LC_ALL','LC_CTYPE','MSYSTEM')) {
    $localeEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$record = [ordered]@{
    timestamp = [DateTime]::UtcNow.ToString('o')
    pid = $PID
    observerExecutable = $current.Path
    mode = $env:ELECTROBUN_RUST_PROBE_MODE
    variant = $env:ELECTROBUN_RUST_PROBE_VARIANT
    sessionId = $current.SessionId
    isSystem = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq 'S-1-5-18'
    userInteractive = [Environment]::UserInteractive
    ansiCodePage = [ElectrobunArchiveLocaleProbe]::GetACP()
    oemCodePage = [ElectrobunArchiveLocaleProbe]::GetOEMCP()
    configuredAnsiCodePage = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Nls\CodePage', 'ACP', $null)
    configuredOemCodePage = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Nls\CodePage', 'OEMCP', $null)
    consoleInputCodePage = [ElectrobunArchiveLocaleProbe]::GetConsoleCP()
    consoleOutputCodePage = [ElectrobunArchiveLocaleProbe]::GetConsoleOutputCP()
    dotNetConsoleInputCodePage = [Console]::InputEncoding.CodePage
    dotNetConsoleOutputCodePage = [Console]::OutputEncoding.CodePage
    systemLocale = if ($systemStatus) { $systemLocale.ToString() } else { $null }
    userLocale = if ($userStatus) { $userLocale.ToString() } else { $null }
    currentCulture = [Globalization.CultureInfo]::CurrentCulture.Name
    currentUICulture = [Globalization.CultureInfo]::CurrentUICulture.Name
    localeEnvironment = $localeEnvironment
}
New-Item -ItemType Directory -Path (Split-Path -Parent $OutputFile) -Force | Out-Null
$record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutputFile -Encoding utf8
$record | ConvertTo-Json -Depth 5 | Write-Host
