# Invoke from the Electrobun checkout after ilammy/msvc-dev-cmd@v1 (arch: arm64).
# Example: pwsh -File ./diagnostic/run.ps1 -Kit ./kit -Seconds 12
param(
    [string]$Kit = "kit",
    [int]$Seconds = 12,
    [string]$Cases = "core,native,reader,local,winrt,core-get,native-get,core-posted,native-posted,core-outer,native-outer,reader-outer,local-outer,winrt-outer"
)
$ErrorActionPreference = "Stop"
$src = (Resolve-Path package/src).Path
$kitRoot = (Resolve-Path $Kit).Path
$report = (New-Item -ItemType Directory -Path "observe-results" -Force).FullName
$tree = Join-Path ([IO.Path]::GetTempPath()) ("observe-" + [Guid]::NewGuid().ToString("N"))
$bin = (New-Item -ItemType Directory -Path (Join-Path $tree "bin") -Force).FullName
New-Item -ItemType Directory -Path (Join-Path $tree "Resources") -Force | Out-Null
try {
    # Match the Spark Kitchen staging set. No CEF payload or extra runtime.
    Get-ChildItem -Path $kitRoot -File | Where-Object {
        $_.Name -match '^(lib)?(NativeWrapper|ElectrobunCore|ElectrobunUI|asar|WebView2Loader)\.dll$|^lib(stdc\+\+\.|gcc_s_|winpthread-)'
    } | Copy-Item -Destination $bin
    foreach ($dll in @("libElectrobunCore.dll","libNativeWrapper.dll")) {
        if (!(Test-Path (Join-Path $bin $dll))) { throw "Missing $dll in $kitRoot" }
    }
    $exe = Join-Path $bin "observe.exe"
    $compilerArgs = @("/nologo","/std:c++20","/EHsc","/MT","/O2","/utf-8","/I$src",
        (Join-Path $PSScriptRoot "observe.cpp"), "/Fo$tree/observe.obj", "/Fe$exe",
        "user32.lib","advapi32.lib","windowsapp.lib")
    & cl.exe @compilerArgs
    if ($LASTEXITCODE -ne 0) { throw "MSVC compile failed" }

    $failed = @()
    foreach ($case in $Cases.Split(",")) {
        $out = Join-Path $report "$case.out.txt"
        $err = Join-Path $report "$case.err.txt"
        $p = Start-Process -FilePath $exe -ArgumentList $case -NoNewWindow -PassThru -WorkingDirectory $bin -RedirectStandardOutput $out -RedirectStandardError $err
        $timedOut = !$p.WaitForExit(1000 * $Seconds)
        if ($timedOut) {
            try { $p.Kill($true) } catch { if (!$p.HasExited) { throw } }
        }
        $p.WaitForExit()
        Write-Host "---- $case exit=$($p.ExitCode) timedOut=$timedOut ----"
        Get-Content -Path $err, $out
        if ($timedOut -or $p.ExitCode -ne 0 -or !(Select-String -Path $err -SimpleMatch "DONE, stopping event loop" -Quiet)) {
            $failed += $case
        }
        $p.Dispose()
    }
    if ($failed.Count) { throw ("Observer diagnostics failed: " + ($failed -join ", ")) }
} finally {
    Remove-Item -LiteralPath $tree -Recurse -Force
}
