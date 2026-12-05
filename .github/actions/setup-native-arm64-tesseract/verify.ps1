param([ValidateSet('Prepare', 'Verify', 'Restore')][string]$Phase = 'Verify')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-EnvironmentValue([string]$Name, [string]$Value) {
    $delimiter = 'ELECTROBUN_OCR_' + [Guid]::NewGuid().ToString('N')
    [IO.File]::AppendAllText($env:GITHUB_ENV, "$Name<<$delimiter`n$Value`n$delimiter`n", [Text.UTF8Encoding]::new($false))
}

if ($Phase -eq 'Prepare') {
    if (-not $IsWindows -or $env:RUNNER_ARCH -ne 'ARM64') {
        throw 'Native OCR setup requires the Windows ARM64 runner.'
    }
    if (-not $env:RUNNER_TEMP -or -not $env:GITHUB_ENV -or -not $env:GITHUB_OUTPUT) {
        throw 'Missing Actions temporary directory or command files.'
    }
    if ($env:TESSDATA_PREFIX) {
        throw 'Native default language-model verification requires no TESSDATA_PREFIX override.'
    }
    $previous = @{}
    foreach ($entry in [Environment]::GetEnvironmentVariables('Process').GetEnumerator()) {
        if ($entry.Key -match '^(MSYS|CHERE_INVOKING)') { $previous[$entry.Key] = [string]$entry.Value }
    }
    $location = Join-Path $env:RUNNER_TEMP ('electrobun-ocr-msys2-' + [Guid]::NewGuid().ToString('N'))
    $stateFile = Join-Path $env:RUNNER_TEMP ('electrobun-ocr-state-' + [Guid]::NewGuid().ToString('N') + '.json')
    @{ previousEnvironment = $previous; installationRoot = (Join-Path $location 'msys64') } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $stateFile -Encoding utf8
    "state-file=$stateFile" >> $env:GITHUB_OUTPUT
    "location=$location" >> $env:GITHUB_OUTPUT
    exit 0
}

$state = Get-Content -LiteralPath $env:OCR_SETUP_STATE -Raw | ConvertFrom-Json -AsHashtable
if ($Phase -eq 'Restore') {
    # setup-msys2 exports MSYSTEM; none of its shell settings should reach the
    # existing Git Bash commands or the app being tested, even on setup failure.
    $names = @('MSYSTEM') + @($state.previousEnvironment.Keys)
    $names += @([Environment]::GetEnvironmentVariables('Process').Keys | Where-Object { $_ -match '^(MSYS|CHERE_INVOKING)' })
    foreach ($name in $names | Sort-Object -Unique) {
        $value = if ($state.previousEnvironment.ContainsKey($name)) { $state.previousEnvironment[$name] } else { '' }
        Write-EnvironmentValue $name $value
    }
    Remove-Item -LiteralPath $env:OCR_SETUP_STATE -Force
    exit 0
}

function Get-PeIdentity([string]$Path) {
    $file = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($file)
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Missing DOS header: $Path" }
        [void]$file.Seek(0x3c, [IO.SeekOrigin]::Begin)
        $offset = $reader.ReadUInt32()
        [void]$file.Seek($offset, [IO.SeekOrigin]::Begin)
        if ($reader.ReadUInt32() -ne 0x4550) { throw "Missing PE header: $Path" }
        $machine = $reader.ReadUInt16()
        return [ordered]@{ path = $Path; machine = ('0x{0:X4}' -f $machine) }
    } finally { $reader.Dispose(); $file.Dispose() }
}

function Get-Version([string]$Path) {
    $lines = & $Path --version 2>&1
    if ($LASTEXITCODE -ne 0) { throw "OCR executable cannot run: $Path" }
    return (($lines | ForEach-Object { $_.ToString() }) -join "`n")
}

if (-not $IsWindows -or $env:RUNNER_ARCH -ne 'ARM64') {
    throw 'This OCR comparison requires the native Windows ARM64 runner.'
}
if (-not $env:SMOKE_TESSERACT -or -not [IO.Path]::IsPathRooted($env:SMOKE_TESSERACT)) {
    throw 'Install the Chocolatey baseline and set its absolute SMOKE_TESSERACT path first.'
}
if (-not $env:MSYS2_LOCATION -or -not [IO.Path]::IsPathFullyQualified($env:MSYS2_LOCATION) -or
    -not [IO.Path]::GetFullPath($env:MSYS2_LOCATION).TrimEnd('\').Equals(
        [IO.Path]::GetFullPath($state.installationRoot).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
    throw 'MSYS2 reported an unexpected native OCR installation root.'
}
if ($env:TESSDATA_PREFIX) { throw 'Native model lookup must not depend on TESSDATA_PREFIX.' }
$baseline = (Resolve-Path -LiteralPath $env:SMOKE_TESSERACT).Path
$native = (Resolve-Path -LiteralPath (Join-Path $env:MSYS2_LOCATION 'clangarm64/bin/tesseract.exe')).Path
$modelDirectory = (Resolve-Path -LiteralPath (Join-Path (Split-Path -Parent $baseline) 'tessdata')).Path
$english = Join-Path $modelDirectory 'eng.traineddata'
if (-not (Test-Path -LiteralPath $english -PathType Leaf)) { throw 'Baseline English language model is missing.' }
$baselineIdentity = Get-PeIdentity $baseline
$nativeIdentity = Get-PeIdentity $native
if ($baselineIdentity.machine -ne '0x8664') { throw 'Expected the x64 Chocolatey baseline.' }
if ($nativeIdentity.machine -ne '0xAA64') { throw 'MSYS2 Tesseract is not native ARM64.' }
$libraries = @(Get-ChildItem -LiteralPath (Split-Path -Parent $native) -Filter '*.dll' -File | ForEach-Object {
    $identity = Get-PeIdentity $_.FullName
    if ($identity.machine -ne '0xAA64') { throw "Non-ARM64 native dependency: $($_.Name)" }
    $identity
})
$baselineIdentity['sha256'] = (Get-FileHash -LiteralPath $baseline -Algorithm SHA256).Hash.ToLowerInvariant()
$nativeIdentity['sha256'] = (Get-FileHash -LiteralPath $native -Algorithm SHA256).Hash.ToLowerInvariant()
$baselineIdentity['version'] = Get-Version $baseline
$nativeIdentity['version'] = Get-Version $native
# Both executables must read the baseline model. Do not compare the bundled
# Chocolatey data against MSYS2's different tessdata_fast package.
foreach ($executable in @($baseline, $native)) {
    $languages = & $executable --tessdata-dir $modelDirectory --list-langs 2>&1
    if ($LASTEXITCODE -ne 0 -or -not ($languages | Where-Object { $_.ToString().Trim() -eq 'eng' })) {
        throw "OCR executable cannot load the shared English model: $executable"
    }
}

# MSYS2's native build resolves ../share/tessdata relative to its executable.
# Copy the baseline models there so both custom OCR and all pytesseract calls
# read the same bytes without a job-wide TESSDATA_PREFIX or Python changes.
$nativeModelDirectory = Join-Path $env:MSYS2_LOCATION 'clangarm64/share/tessdata'
New-Item -ItemType Directory -Path $nativeModelDirectory -Force | Out-Null
$copiedModels = @(foreach ($name in @('eng.traineddata', 'osd.traineddata')) {
    $source = Join-Path $modelDirectory $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Baseline language model is missing: $name" }
    $destination = Join-Path $nativeModelDirectory $name
    Copy-Item -LiteralPath $source -Destination $destination -Force
    $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    $destinationHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sourceHash -ne $destinationHash) { throw "Copied native language model differs from baseline: $name" }
    [ordered]@{ name = $name; source = $source; destination = $destination; sha256 = $destinationHash; bytes = (Get-Item -LiteralPath $destination).Length }
})
$nativeDefaultLanguages = & $native --list-langs 2>&1
if ($LASTEXITCODE -ne 0) { throw 'Native OCR cannot list its default language models.' }
$nativeDefaultLanguages = ($nativeDefaultLanguages | ForEach-Object { $_.ToString() }) -join "`n"
if ($nativeDefaultLanguages -notmatch 'List of available languages in "([^"]+)"') {
    throw "Native OCR did not report its default model directory: $nativeDefaultLanguages"
}
$reportedModelDirectory = [IO.Path]::GetFullPath($Matches[1]).TrimEnd('\', '/')
if (-not $reportedModelDirectory.Equals([IO.Path]::GetFullPath($nativeModelDirectory).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
    throw "Native OCR selected a different default model directory: $reportedModelDirectory"
}
foreach ($language in @('eng', 'osd')) {
    if ($nativeDefaultLanguages -notmatch "(?m)^$language`r?$") { throw "Native OCR cannot find the copied $language model by default." }
}
$receipt = [ordered]@{
    schema = 2; baseline = $baselineIdentity; native = $nativeIdentity;
    sharedModel = [ordered]@{
        directory = $modelDirectory; path = $english;
        sha256 = (Get-FileHash -LiteralPath $english -Algorithm SHA256).Hash.ToLowerInvariant();
        bytes = (Get-Item -LiteralPath $english).Length
    };
    nativeDefaultModels = [ordered]@{ directory = $nativeModelDirectory; listLanguages = $nativeDefaultLanguages; files = $copiedModels };
    nativeLibraries = $libraries
}
$output = if ($env:OCR_DIAGNOSTICS_DIRECTORY) { $env:OCR_DIAGNOSTICS_DIRECTORY } else { Join-Path $env:RUNNER_TEMP 'ocr-replay' }
New-Item -ItemType Directory -Path $output -Force | Out-Null
$json = $receipt | ConvertTo-Json -Depth 8
[IO.File]::WriteAllText((Join-Path $output 'native-tesseract-setup.json'), $json + "`n", [Text.UTF8Encoding]::new($false))
Write-Host $json
# Only expose the verified executable. The installer adds its msys2.cmd wrapper
# to PATH, but no native compiler/library directory is added to application PATH.
Write-EnvironmentValue 'SMOKE_NATIVE_TESSERACT' $native
Write-EnvironmentValue 'SMOKE_TESSDATA_DIR' $modelDirectory
Write-EnvironmentValue 'SMOKE_NATIVE_TESSERACT_READY' '1'
