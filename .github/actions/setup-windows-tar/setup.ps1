param([Parameter(Mandatory=$true)][ValidateSet('Prepare','Verify','Restore')][string]$Phase)
$ErrorActionPreference = 'Stop'

function Write-EnvironmentValue([string]$Name, [string]$Value) {
    $delimiter = 'ELECTROBUN_' + [Guid]::NewGuid().ToString('N')
    [IO.File]::AppendAllText($env:GITHUB_ENV, "$Name<<$delimiter`n$Value`n$delimiter`n", [Text.UTF8Encoding]::new($false))
}

function Invoke-Checked([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds = 30, [hashtable]$Environment = @{}) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $FilePath
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    foreach ($entry in $Environment.GetEnumerator()) { $start.Environment[$entry.Key] = [string]$entry.Value }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw "Cannot start $FilePath" }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill($true)
            if (-not $process.WaitForExit(5000)) { throw "Timed-out archive command did not terminate within 5 seconds: $FilePath" }
            throw "Archive capability command exceeded $TimeoutSeconds seconds: $FilePath"
        }
        $drained = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdout, $stderr))
        if (-not $drained.Wait(5000)) { throw "Archive command output did not close within 5 seconds: $FilePath" }
        $text = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw "Archive capability command failed ($($process.ExitCode)): $FilePath`n$text" }
        return $text.Trim()
    } finally { $process.Dispose() }
}

if ($Phase -eq 'Prepare') {
    if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString() -ne 'X64') {
        throw 'Native Windows archive setup requires Windows x64'
    }
    if (-not $env:RUNNER_TEMP -or -not $env:GITHUB_ENV -or -not $env:GITHUB_OUTPUT) { throw 'Missing Actions temporary directory or command files' }
    $previous = @{}
    foreach ($entry in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) {
        if ($entry.Key -match '^(MSYS|CHERE_INVOKING)') { $previous[$entry.Key] = [string]$entry.Value }
    }
    $release = -not (Test-Path -LiteralPath 'C:\msys64\usr\bin\pacman.exe' -PathType Leaf)
    $location = Join-Path $env:RUNNER_TEMP ('electrobun-msys2-' + [Guid]::NewGuid().ToString('N'))
    $root = if ($release) { Join-Path $location 'msys64' } else { 'C:\msys64' }
    $state = Join-Path $env:RUNNER_TEMP ('electrobun-windows-tar-state-' + [Guid]::NewGuid().ToString('N') + '.json')
    @{ previousEnvironment = $previous; installationRoot = $root } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $state -Encoding utf8
    "state-file=$state" >> $env:GITHUB_OUTPUT
    "release=$($release.ToString().ToLowerInvariant())" >> $env:GITHUB_OUTPUT
    "location=$location" >> $env:GITHUB_OUTPUT
    exit 0
}

$state = Get-Content -LiteralPath $env:ELECTROBUN_TAR_SETUP_STATE -Raw | ConvertFrom-Json -AsHashtable
if ($Phase -eq 'Restore') {
    # The pinned setup action exports MSYSTEM. Preserve any existing MSYS2/Git
    # Bash settings, including absent values, even if package installation fails.
    $names = @('MSYSTEM') + @($state.previousEnvironment.Keys)
    $names += @([Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { $_ -match '^(MSYS|CHERE_INVOKING)' })
    foreach ($name in $names | Sort-Object -Unique) {
        $value = if ($state.previousEnvironment.ContainsKey($name)) { $state.previousEnvironment[$name] } else { '' }
        Write-EnvironmentValue $name $value
    }
    Remove-Item -LiteralPath $env:ELECTROBUN_TAR_SETUP_STATE -Force
    exit 0
}

$root = $env:ELECTROBUN_TAR_MSYS2_LOCATION
if ([string]::IsNullOrWhiteSpace($root) -or -not [IO.Path]::IsPathFullyQualified($root) -or -not (Test-Path -LiteralPath $root -PathType Container)) {
    throw 'MSYS2 setup did not report an absolute existing installation root'
}
if (-not [IO.Path]::GetFullPath($root).TrimEnd('\').Equals([IO.Path]::GetFullPath($state.installationRoot).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
    throw 'MSYS2 setup reported an unexpected installation root'
}
$pacman = Join-Path $root 'usr\bin\pacman.exe'
# Install the same reviewed archive build regardless of the runner's bundled
# package database. The setup action above supplies its managed dependencies.
# Version and SHA256: https://packages.msys2.org/packages/mingw-w64-ucrt-x86_64-libarchive
$packageName = 'mingw-w64-ucrt-x86_64-libarchive'
$packageVersion = '3.8.11-3'
$packageFile = "$packageName-$packageVersion-any.pkg.tar.zst"
$packageUrl = "https://mirror.msys2.org/mingw/ucrt64/$packageFile"
$packageSha256 = '36b448b5129fa5555092c9bf2b98da9cd53be810019218ec4f370ab3c578b59a'
$downloadDirectory = Join-Path $env:RUNNER_TEMP ('electrobun-libarchive-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $downloadDirectory | Out-Null
$download = Join-Path $downloadDirectory $packageFile
$client = [Net.Http.HttpClient]::new()
try {
    $client.Timeout = [TimeSpan]::FromSeconds(120)
    $bytes = $client.GetByteArrayAsync($packageUrl).GetAwaiter().GetResult()
    [IO.File]::WriteAllBytes($download, $bytes)
    $downloadHash = (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($downloadHash -ne $packageSha256) { throw "Pinned libarchive package SHA256 mismatch: $downloadHash" }
    $msysDownload = Invoke-Checked (Join-Path $root 'usr\bin\cygpath.exe') @('-u', '-a', $download)
    $installOutput = Invoke-Checked $pacman @('-U', '--noconfirm', '--needed', $msysDownload) 180
    Write-Host $installOutput
} finally {
    $client.Dispose()
    Remove-Item -LiteralPath $downloadDirectory -Recurse -Force
}
$package = Invoke-Checked $pacman @('-Q', $packageName)
if ($package -ne "$packageName $packageVersion") { throw "Pinned libarchive package version mismatch: $package" }
# The official package declares these dependencies without minimum versions.
# Record the resolved DLL packages rather than claiming they are all pinned.
$dependencyNames = @('bzip2', 'expat', 'libb2', 'libiconv', 'lz4', 'pcre2', 'xz', 'zlib', 'zstd') | ForEach-Object { "mingw-w64-ucrt-x86_64-$_" }
$dependencyVersions = Invoke-Checked $pacman (@('-Q') + $dependencyNames)
$bin = Join-Path $root 'ucrt64\bin'
$tar = Join-Path $bin 'bsdtar.exe'
if (-not (Test-Path -LiteralPath $tar -PathType Leaf)) { throw "Native UCRT64 tar is missing: $tar" }
$version = Invoke-Checked $tar @('--version')
if ($version -notmatch '\bliblzma/' -or $version -notmatch '\bbz2lib/') { throw "Native tar lacks built-in XZ or bzip2 support: $version" }

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$dumpbins = Invoke-Checked $vswhere @('-latest','-products','*','-requires','Microsoft.VisualStudio.Component.VC.Tools.x86.x64','-find','VC\Tools\MSVC\**\bin\Hostx64\x64\dumpbin.exe')
$dumpbin = @($dumpbins -split '\r?\n' | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
if (-not $dumpbin) { throw 'Cannot find native MSVC dumpbin for archive dependency verification' }
$archives = @(Get-ChildItem -LiteralPath $bin -Filter '*archive*.dll' -File)
if (-not $archives.Count) { throw 'Native libarchive DLL is missing' }
$imports = @{}
foreach ($binary in @($tar) + @($archives.FullName)) {
    $dependencies = Invoke-Checked $dumpbin @('/DEPENDENTS', $binary) 10
    if ($dependencies -match '(?im)^\s*(msys-2\.0|cygwin1)\.dll\s*$') { throw "Archive tooling must not depend on the MSYS or Cygwin runtime: $binary" }
    $imports[[IO.Path]::GetFileName($binary)] = $dependencies
}
$installedTar = $tar
$installedExecutableSha256 = (Get-FileHash -LiteralPath $installedTar -Algorithm SHA256).Hash.ToLowerInvariant()
$manifestEvidence = @{ enabled = $false }
if ($env:ELECTROBUN_TAR_UTF8_MANIFEST -eq 'true') {
    # Modify only an isolated executable, together with byte-identical copies
    # of its local native DLL closure. The installed package and OS stay intact.
    $isolated = Join-Path $env:RUNNER_TEMP ('electrobun-native-tar-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $isolated | Out-Null
    $pending = [Collections.Generic.Queue[string]]::new()
    $pending.Enqueue($tar)
    $copied = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    while ($pending.Count) {
        $source = $pending.Dequeue()
        $name = [IO.Path]::GetFileName($source)
        if ($copied.ContainsKey($name)) { continue }
        $destination = Join-Path $isolated $name
        Copy-Item -LiteralPath $source -Destination $destination
        $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) { throw "Native archive copy changed bytes: $name" }
        $copied[$name] = @{ source = $source; destination = $destination; sha256 = $hash }
        $dependencies = Invoke-Checked $dumpbin @('/DEPENDENTS', $source) 10
        if ($dependencies -match '(?im)^\s*(msys-2\.0|cygwin1)\.dll\s*$') { throw "Native archive DLL closure depends on MSYS or Cygwin: $name" }
        foreach ($match in [regex]::Matches($dependencies, '(?im)^\s*([a-z0-9_.-]+\.dll)\s*$')) {
            $dependency = Join-Path $bin $match.Groups[1].Value
            if (Test-Path -LiteralPath $dependency -PathType Leaf) { $pending.Enqueue($dependency) }
        }
    }
    $tar = Join-Path $isolated 'bsdtar.exe'
    $sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
    $mt = Get-ChildItem -LiteralPath $sdkBin -Directory | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'x64\mt.exe' } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $mt) { throw 'Cannot find Windows SDK x64 mt.exe for the isolated native tar manifest' }
    $originalManifest = Join-Path $isolated 'original.manifest'
    $utf8Manifest = Join-Path $isolated 'utf8.manifest'
    $embeddedManifest = Join-Path $isolated 'embedded.manifest'
    $null = Invoke-Checked $mt @('-nologo', "-inputresource:$tar;#1", "-out:$originalManifest") 30
    & (Join-Path $PSScriptRoot 'merge-manifest.ps1') -InputManifest $originalManifest -OutputManifest $utf8Manifest
    $null = Invoke-Checked $mt @('-nologo', '-validate_manifest', '-manifest', $utf8Manifest) 30
    $null = Invoke-Checked $mt @('-nologo', '-manifest', $utf8Manifest, "-outputresource:$tar;#1") 30
    $null = Invoke-Checked $mt @('-nologo', "-inputresource:$tar;#1", "-out:$embeddedManifest") 30
    $embedded = [Xml.XmlDocument]::new()
    $embedded.Load($embeddedManifest)
    $activeCodePage = $embedded.SelectSingleNode('//*[local-name()="activeCodePage" and namespace-uri()="http://schemas.microsoft.com/SMI/2019/WindowsSettings"]')
    if (-not $activeCodePage -or $activeCodePage.InnerText -ne 'UTF-8') { throw 'Native tar UTF-8 manifest did not persist in the isolated executable' }
    $manifestEvidence = @{
        enabled = $true; mt = $mt; directory = $isolated; files = $copied
        executableSha256Before = $copied['bsdtar.exe'].sha256
        executableSha256After = (Get-FileHash -LiteralPath $tar -Algorithm SHA256).Hash.ToLowerInvariant()
        originalManifest = Get-Content -LiteralPath $originalManifest -Raw
        embeddedManifest = Get-Content -LiteralPath $embeddedManifest -Raw
    }
    $version = Invoke-Checked $tar @('--version')
    if ($version -notmatch '\bliblzma/' -or $version -notmatch '\bbz2lib/') { throw "Isolated native tar lacks built-in XZ or bzip2 support: $version" }
    if ((Get-FileHash -LiteralPath $installedTar -Algorithm SHA256).Hash.ToLowerInvariant() -ne $installedExecutableSha256) { throw 'Installed native tar changed while preparing the isolated executable' }
}
$node = (Get-Command node -ErrorAction Stop).Source
$test = Join-Path $env:GITHUB_WORKSPACE 'package\scripts\windows-tar.test.mjs'
$metadata = @{ verifiedAt = [DateTime]::UtcNow.ToString('o'); tar = $tar; installedExecutableSha256 = $installedExecutableSha256; version = $version; package = $package; packagePin = @{ url = $packageUrl; sha256 = $downloadHash; version = $packageVersion }; dependencyVersions = $dependencyVersions; imports = $imports; manifest = $manifestEvidence; capabilityTestsPassed = $false }
if ($env:ELECTROBUN_TAR_DIAGNOSTICS) {
    New-Item -ItemType Directory -Path $env:ELECTROBUN_TAR_DIAGNOSTICS -Force | Out-Null
    $metadata | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $env:ELECTROBUN_TAR_DIAGNOSTICS 'archive-tool.json') -Encoding utf8
}
$testOutput = Invoke-Checked $node @('--test', $test) 180 @{ ELECTROBUN_WINDOWS_TAR_BINARY = $tar }
$metadata.capabilityTestsPassed = $true
if ($env:ELECTROBUN_TAR_DIAGNOSTICS) {
    $metadata | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $env:ELECTROBUN_TAR_DIAGNOSTICS 'archive-tool.json') -Encoding utf8
    $testOutput | Set-Content -LiteralPath (Join-Path $env:ELECTROBUN_TAR_DIAGNOSTICS 'capability-tests.log') -Encoding utf8
}
Write-Host ($metadata | ConvertTo-Json -Depth 5)
Write-Host $testOutput
# Never replace System32 tar or add UCRT/MSYS binaries to PATH. The setup action
# adds only its msys2.cmd wrapper directory; normal Git Bash resolution remains.
Write-EnvironmentValue 'ELECTROBUN_WINDOWS_TAR_BINARY' $tar
"tar-binary=$tar" >> $env:GITHUB_OUTPUT
