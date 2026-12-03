# Diagnostic-only machine-wide Evergreen update, before the interactive bridge.
# Microsoft documents elevated /silent /install for per-machine deployment:
# https://learn.microsoft.com/microsoft-edge/webview2/concepts/distribution
# Official x64 link https://go.microsoft.com/fwlink/?linkid=2124701 resolved to
# this immutable payload on 2026-12-03. Do not confuse the installer's outer
# Edge Update engine FileVersion with the installed WebView2 browser version.
$ErrorActionPreference = 'Stop'

if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:ELECTROBUN_FOCUSED_VARIANT -ne 'namespace-runtime-update' -or
    $env:RUNNER_NAME -notlike 'nsc-runner-*' -or $env:RUNNER_ARCH -ne 'X64' -or
    -not [Environment]::Is64BitProcess -or
    [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
    throw 'This diagnostic installer requires the Namespace x64 Actions SYSTEM worker'
}
if ([string]::IsNullOrWhiteSpace($env:ELECTROBUN_FOCUSED_OUTPUT) -or
    [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    throw 'Expected job-local diagnostic output and runner temporary directory'
}

$expectedVersion = '158.0.4370.45'
$installerUrl = 'https://msedge.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/58f85fae-b5f5-4443-9b8d-6d4cf627d6f6/MicrosoftEdgeWebView2RuntimeInstallerX64.exe'
$expectedSha256 = '45769d66809a9652050f8a91ab5329881b65cc4123fe7c733841deefbef91bf6'
$expectedBytes = 294302984
$clientKey = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
$output = [IO.Path]::GetFullPath($env:ELECTROBUN_FOCUSED_OUTPUT)
[IO.Directory]::CreateDirectory($output) | Out-Null
$reportPath = Join-Path $output 'runtime-install.json'
# Keep the large installer outside the uploaded evidence directory.
$downloadDirectory = Join-Path $env:RUNNER_TEMP ('electrobun-webview2-installer-' + [Guid]::NewGuid().ToString('N'))
$installerPath = Join-Path $downloadDirectory 'MicrosoftEdgeWebView2RuntimeInstallerX64.exe'
$report = [ordered]@{
    schemaVersion = 1
    startedAt = [DateTime]::UtcNow.ToString('o')
    status = 'running'
    phase = 'initial'
    expectedVersion = $expectedVersion
    installedVersion = $null
    machineRegistryVersionBefore = $null
    machineRegistryVersionAfter = $null
    installedExecutablePath = $null
    installedExecutableMachine = $null
    installerUrl = $installerUrl
    installerSha256 = $null
    installerBytes = $null
    signerName = $null
    signerThumbprint = $null
    signatureStatus = $null
    downloadSeconds = $null
    installSeconds = $null
    installerPid = $null
    installerExitCode = $null
    timedOut = $false
    timeoutContainment = $null
    cleanupError = $null
    error = $null
}

function Save-Report {
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $reportPath -Encoding utf8
}

function Get-MachineRuntimeVersion {
    $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry32)
    try {
        $key = $registry.OpenSubKey($clientKey)
        if (-not $key) { return $null }
        try { return [string]$key.GetValue('pv', $null) }
        finally { $key.Dispose() }
    } finally { $registry.Dispose() }
}

function Get-ExecutableMachine([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw 'Runtime executable lacks an MZ header' }
        $stream.Position = 0x3c
        $peOffset = $reader.ReadUInt32()
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) { throw 'Runtime executable lacks a PE header' }
        return $reader.ReadUInt16()
    } finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

Save-Report
try {
    $report.machineRegistryVersionBefore = Get-MachineRuntimeVersion
    $report.phase = 'download'
    Save-Report
    [IO.Directory]::CreateDirectory($downloadDirectory) | Out-Null
    $downloadTimer = [Diagnostics.Stopwatch]::StartNew()
    & curl.exe --fail --location --silent --show-error --proto '=https' --proto-redir '=https' `
        --connect-timeout 30 --max-time 180 --output $installerPath $installerUrl
    $downloadExitCode = $LASTEXITCODE
    $report.downloadSeconds = $downloadTimer.Elapsed.TotalSeconds
    if ($downloadExitCode -ne 0) { throw "Official installer download failed with exit code $downloadExitCode" }

    $report.phase = 'verify-installer'
    $report.installerBytes = (Get-Item -LiteralPath $installerPath).Length
    $report.installerSha256 = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($report.installerBytes -ne $expectedBytes -or $report.installerSha256 -ne $expectedSha256) {
        throw 'Official installer bytes differ from the reviewed pinned payload'
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $installerPath
    $report.signatureStatus = $signature.Status.ToString()
    if ($signature.SignerCertificate) {
        $report.signerName = $signature.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        $report.signerThumbprint = $signature.SignerCertificate.Thumbprint
    }
    Save-Report
    if ($report.signatureStatus -ne 'Valid' -or $report.signerName -ne 'Microsoft Corporation') {
        throw 'Pinned installer does not have a valid Microsoft Corporation Authenticode signature'
    }

    $report.phase = 'install'
    $installTimer = [Diagnostics.Stopwatch]::StartNew()
    $installer = Start-Process -FilePath $installerPath -ArgumentList '/silent', '/install' -PassThru
    $report.installerPid = $installer.Id
    Save-Report
    if (-not $installer.WaitForExit(300000)) {
        $report.timedOut = $true
        $report.installSeconds = $installTimer.Elapsed.TotalSeconds
        # Terminate only this owned installer process tree; never kill unrelated
        # WebView2 applications or modify persistent Namespace profile settings.
        try {
            $installer.Kill($true)
            $report.timeoutContainment = if ($installer.WaitForExit(5000)) { 'owned-parent-exited' } else { 'owned-parent-exit-unconfirmed' }
        } catch { $report.timeoutContainment = $_.Exception.GetType().FullName }
        throw 'WebView2 standalone installation exceeded its five-minute deadline'
    }
    $report.installSeconds = $installTimer.Elapsed.TotalSeconds
    $report.installerExitCode = $installer.ExitCode
    if ($installer.ExitCode -ne 0) { throw "WebView2 standalone installer exited $($installer.ExitCode)" }

    $report.phase = 'verify-machine-runtime'
    $report.machineRegistryVersionAfter = Get-MachineRuntimeVersion
    if ($report.machineRegistryVersionAfter -ne $expectedVersion) {
        throw "Machine-wide runtime is '$($report.machineRegistryVersionAfter)', expected '$expectedVersion'"
    }
    $browserPath = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) "Microsoft\EdgeWebView\Application\$expectedVersion\msedgewebview2.exe"
    $report.installedExecutablePath = $browserPath
    $report.installedVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($browserPath).ProductVersion
    $report.installedExecutableMachine = Get-ExecutableMachine $browserPath
    if ($report.installedVersion -ne $expectedVersion -or $report.installedExecutableMachine -ne 0x8664) {
        throw 'Installed machine-wide browser version/architecture does not match the reviewed x64 runtime'
    }
    # This receipt verifies installation only. run.mjs must separately match
    # runneradmin's actual ancestry-linked Kitchen browser processes to this
    # version while retaining the original application browser arguments.
    $report.status = 'passed'
    $report.phase = 'complete'
} catch {
    $report.status = 'failed'
    $report.error = $_.Exception.Message
    throw
} finally {
    $report.finishedAt = [DateTime]::UtcNow.ToString('o')
    if (Test-Path -LiteralPath $downloadDirectory) {
        # Kill(true) can return before descendants exit. A locked temporary
        # download must not mask the original installation failure/timeout.
        try { Remove-Item -LiteralPath $downloadDirectory -Recurse -Force }
        catch { $report.cleanupError = $_.Exception.Message }
    }
    Save-Report
    Write-Host ('WEBVIEW2_INSTALL ' + ($report | ConvertTo-Json -Depth 6 -Compress))
}
