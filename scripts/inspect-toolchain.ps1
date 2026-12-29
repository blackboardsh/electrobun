param([string]$ActionName, [int]$MaxSeconds)
$ErrorActionPreference = 'Stop'
$env:ELECTROBUN_KITCHEN_MAIN_PROCESS = 'rust'
$env:ELECTROBUN_KITCHEN_RENDERER = 'native'
$watch = [Diagnostics.Stopwatch]::StartNew()
$homes = @($env:HUTCH_HOME, $env:DASH_HOME)
foreach ($homePath in @($env:USERPROFILE,$env:HOME)) {
  if ($homePath) { $homes += "$homePath\.hutch" }
}
function Show-Staging {
  foreach ($dir in $homes | Where-Object { $_ } | Sort-Object -Unique) {
    Get-ChildItem -Path "$dir\state\tmp\toolchain-*-rust-*.tmp" -ErrorAction SilentlyContinue | Select-Object Name, Length, LastWriteTimeUtc | Format-Table -AutoSize
    $base = "$dir\toolchains\rust\1.101.0"
    Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue | ForEach-Object {
      Write-Output "$($_.Name) marker=$(Test-Path "$($_.FullName)\.hutch-toolchain") rustc=$(Test-Path "$($_.FullName)\bin\rustc.exe") cargo=$(Test-Path "$($_.FullName)\bin\cargo.exe")"
      if ($_.Name -like '*.extract-tmp') {
        Get-ChildItem -LiteralPath $_.FullName | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Name | Select-Object -Last 5 }
      }
    }
  }
}
function Show-Descendants([int]$RootId) {
  $properties = @('Name','ProcessId','ParentProcessId','ReadTransferCount','WriteTransferCount','KernelModeTime','UserModeTime','WorkingSetSize')
  $processes = Get-CimInstance -ClassName Win32_Process -Property $properties
  $ids = [Collections.Generic.HashSet[int]]::new()
  [void]$ids.Add($RootId)
  do {
    $before = $ids.Count
    foreach ($row in $processes) {
      if ($ids.Contains($row.ParentProcessId)) { [void]$ids.Add($row.ProcessId) }
    }
  } until ($ids.Count -eq $before)
  $processes | Where-Object { $ids.Contains($_.ProcessId) } | ForEach-Object {
    "$($_.Name) pid=$($_.ProcessId) parent=$($_.ParentProcessId) read=$($_.ReadTransferCount) write=$($_.WriteTransferCount) cpu=$($_.KernelModeTime+$_.UserModeTime) working=$($_.WorkingSetSize)"
  }
}
$dirs = @((Get-Command rustc.exe,cargo.exe -All -ErrorAction SilentlyContinue) | ForEach-Object { Split-Path $_.Source })
$env:Path = (($env:Path -split ';') | Where-Object { $_ -and $_.TrimEnd('\') -notin $dirs }) -join ';'
if (Get-Command rustc.exe -ErrorAction SilentlyContinue) { throw 'Test requires a managed install' }
if (!(Test-Path $env:PROBE_VERIFIED_ENGINE)) { throw 'Missing new engine' }
Get-Command hutch | Select-Object Name,Source
Show-Staging
$proc = Start-Process -FilePath (Get-Command hutch).Source -ArgumentList @('electrobun',$ActionName,'--env=dev') -WorkingDirectory "$env:GITHUB_WORKSPACE\kitchen" -PassThru -NoNewWindow
while (!$proc.WaitForExit(15000)) {
  Write-Output "$ActionName elapsed=$($watch.Elapsed.TotalSeconds) seconds"
  Show-Staging
  try { Show-Descendants $proc.Id } catch { Write-Warning $_ }
  if ($watch.Elapsed.TotalSeconds -gt $MaxSeconds -and !$proc.HasExited) {
    taskkill.exe /PID $proc.Id /T /F
    throw "$ActionName exceeded time budget"
  }
}
Write-Output "$ActionName code=$($proc.ExitCode) elapsed=$($watch.Elapsed.TotalSeconds)"
Show-Staging
if ($proc.ExitCode -ne 0) { throw "Hutch $ActionName failed" }
