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
            $process.WaitForExit()
            throw "Archive capability command exceeded $TimeoutSeconds seconds: $FilePath"
        }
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
$package = Invoke-Checked (Join-Path $root 'usr\bin\pacman.exe') @('-Q','mingw-w64-ucrt-x86_64-libarchive')
$node = (Get-Command node -ErrorAction Stop).Source
$test = Join-Path $env:GITHUB_WORKSPACE 'package\scripts\windows-tar.test.mjs'
$metadata = @{ verifiedAt = [DateTime]::UtcNow.ToString('o'); tar = $tar; version = $version; package = $package; imports = $imports; capabilityTestsPassed = $false }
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
