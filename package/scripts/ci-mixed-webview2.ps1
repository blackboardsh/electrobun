# Keep the image's installed WebView2 for all native-only checks. For the
# mixed WebView2/CEF fixture, use Microsoft's Fixed Version distribution
# with support for separate Win32 classes. No machine-wide installation.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:RUNNER_OS -ne 'Windows' -or $env:RUNNER_ARCH -ne 'X64') {
    throw 'This fixed WebView2 distribution is Windows x64 only'
}
$version = '159.0.4402.78'
$archive = "Microsoft.WebView2.FixedVersionRuntime.$version.x64"
$destination = Join-Path $env:RUNNER_TEMP 'mixed-webview2'
$path = Join-Path $destination "$archive.cab"
New-Item -ItemType Directory -Path $destination | Out-Null
try {
    # https://developer.microsoft.com/microsoft-edge/webview2/#download
    Invoke-WebRequest -Uri "https://msedge.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/bedba21e-005c-4139-81c2-3d01146d4940/$archive.cab" -OutFile $path -TimeoutSec 180 -MaximumRetryCount 2
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne 'd54077f554cd2c9091184320396a4264dc21507c21c5985b487287ab9840682a') {
        throw 'Unexpected fixed WebView2 archive digest'
    }
    & expand.exe $path '-F:*' $destination | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "WebView2 extraction failed ($LASTEXITCODE)" }
    $runtime = Join-Path $destination $archive
    $exe = Get-Item -LiteralPath (Join-Path $runtime 'msedgewebview2.exe')
    $signature = Get-AuthenticodeSignature -LiteralPath $exe.FullName
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)' -or $exe.VersionInfo.ProductVersion -ne $version) {
        throw 'Unexpected WebView2 executable signature or version'
    }
    # Microsoft requires read/execute for sandboxed child processes on
    # unpackaged Fixed Version installations. Scope this to the test runtime.
    & icacls.exe $runtime /grant '*S-1-15-2-1:(OI)(CI)(RX)' '*S-1-15-2-2:(OI)(CI)(RX)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "WebView2 permissions failed ($LASTEXITCODE)" }
    Write-Host "Verified WebView2 $version for the mixed-renderer fixture"
    "ELECTROBUN_TEST_MIXED_WEBVIEW2=$runtime" >> $env:GITHUB_ENV
} finally {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
}
