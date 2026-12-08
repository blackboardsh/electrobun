param(
  [Parameter(Mandatory = $true)][string]$TargetPath,
  [Parameter(Mandatory = $true)][string]$ReadyPath,
  [Parameter(Mandatory = $true)][string]$ReleasePath,
  [Parameter(Mandatory = $true)][int]$LifetimeMilliseconds
)

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class ElectrobunLifecycleBlockerNative {
  [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode,
    ExactSpelling = true, SetLastError = true)]
  public static extern SafeFileHandle CreateFile(
    string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes,
    uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);
}
'@

$attributes = [IO.File]::GetAttributes($TargetPath)
if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
  throw 'The lifecycle blocker must open a physical fixture file or directory'
}
$directory = [bool]($attributes -band [IO.FileAttributes]::Directory)
# GENERIC_READ, shared read/write, OPEN_EXISTING. Omitting FILE_SHARE_DELETE
# holds the same kind of rename-blocking handle as an open Explorer directory.
# https://learn.microsoft.com/windows/win32/api/fileapi/nf-fileapi-createfilew
$desiredAccess = [uint32]2147483648
$shareMode = [uint32]3
$flags = if ($directory) { [uint32]33554432 } else { [uint32]128 }
$handle = [ElectrobunLifecycleBlockerNative]::CreateFile(
  $TargetPath, $desiredAccess, $shareMode, [IntPtr]::Zero, [uint32]3, $flags, [IntPtr]::Zero)
$lastError = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
try {
  if ($handle.IsInvalid) {
    throw [ComponentModel.Win32Exception]::new($lastError)
  }
  $ready = [ordered]@{
    pid = $PID
    path = [IO.Path]::GetFullPath($TargetPath)
    kind = $(if ($directory) { 'directory' } else { 'file' })
    desiredAccess = $desiredAccess
    shareMode = $shareMode
    shareDelete = $false
    flagsAndAttributes = $flags
    openedAt = [DateTime]::UtcNow.ToString('o')
  }
  $partial = $ReadyPath + '.partial'
  [IO.File]::WriteAllText($partial, ($ready | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($partial, $ReadyPath)
  $lifetime = [Diagnostics.Stopwatch]::StartNew()
  while (-not [IO.File]::Exists($ReleasePath)) {
    if ($lifetime.ElapsedMilliseconds -ge $LifetimeMilliseconds) {
      throw "The lifecycle blocker exceeded its ${LifetimeMilliseconds}ms lifetime"
    }
    Start-Sleep -Milliseconds 50
  }
} finally {
  if ($null -ne $handle) { $handle.Dispose() }
}
