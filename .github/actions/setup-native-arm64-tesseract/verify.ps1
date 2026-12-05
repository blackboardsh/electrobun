$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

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
$receipt = [ordered]@{
    schema = 1; baseline = $baselineIdentity; native = $nativeIdentity;
    sharedModel = [ordered]@{
        directory = $modelDirectory; path = $english;
        sha256 = (Get-FileHash -LiteralPath $english -Algorithm SHA256).Hash.ToLowerInvariant();
        bytes = (Get-Item -LiteralPath $english).Length
    };
    nativeLibraries = $libraries
}
$output = Join-Path $env:RUNNER_TEMP 'ocr-replay'
New-Item -ItemType Directory -Path $output -Force | Out-Null
$json = $receipt | ConvertTo-Json -Depth 8
[IO.File]::WriteAllText((Join-Path $output 'native-tesseract-setup.json'), $json + "`n", [Text.UTF8Encoding]::new($false))
Write-Host $json
"SMOKE_NATIVE_TESSERACT=$native" >> $env:GITHUB_ENV
"SMOKE_TESSDATA_DIR=$modelDirectory" >> $env:GITHUB_ENV
