param(
    [string]$ToolsRoot = $(if ($env:RUNNER_TEMP) {
        Join-Path $env:RUNNER_TEMP 'electrobun-windows-signing'
    } else {
        Join-Path ([IO.Path]::GetTempPath()) 'electrobun-windows-signing'
    }),
    [switch]$InstallAzureCli
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($env:OS -ne 'Windows_NT') {
    throw 'Windows signing tools must be prepared on Windows.'
}

# Keep these together when updating the signing client. This package has x64
# and x86 binaries, so use the x64 toolchain on both Windows runner architectures.
$clientVersion = '1.0.151'
$clientSha256 = '35375A4BC4E1102DA729FC3D8D9925F774C3BAAE6B8B7FF6398D948CA9AB0D8A'
$ToolsRoot = [IO.Path]::GetFullPath($ToolsRoot)
[IO.Directory]::CreateDirectory($ToolsRoot) | Out-Null

function Assert-X64Pe([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Not a PE file: $Path" }
        $stream.Position = 0x3c
        $peOffset = $reader.ReadInt32()
        if ($peOffset -lt 0x40 -or $peOffset -gt ($stream.Length - 6)) {
            throw "Invalid PE header: $Path"
        }
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550 -or $reader.ReadUInt16() -ne 0x8664) {
            throw "Expected an x64 PE executable or DLL: $Path"
        }
    } finally {
        $reader.Dispose()
    }
}

function Set-BuildEnvironment([string]$Name, [string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Contains("`n") -or $Value.Contains("`r")) {
        throw "Invalid build environment value for $Name"
    }
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
    if ($env:GITHUB_ENV) {
        [IO.File]::AppendAllText($env:GITHUB_ENV, "$Name=$Value`n", [Text.UTF8Encoding]::new($false))
    }
}

$sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$sdkVersions = @(Get-ChildItem -LiteralPath $sdkBin -Directory | Where-Object {
    $_.Name -match '^\d+\.\d+\.\d+\.\d+$'
} | Sort-Object { [version]$_.Name } -Descending)
$signtool = $null
foreach ($sdkVersion in $sdkVersions) {
    # Artifact Signing does not support the older 20348 SDK.
    if ([version]$sdkVersion.Name -lt [version]'10.0.22621.0') { continue }
    $candidate = Join-Path $sdkVersion.FullName 'x64\signtool.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $signtool = $candidate
        break
    }
}
if (-not $signtool) {
    throw 'Install Windows SDK 10.0.22621.0 or newer with its x64 SignTool before enabling Azure signing.'
}
Assert-X64Pe $signtool

$packagePath = Join-Path $ToolsRoot "microsoft.artifactsigning.client.$clientVersion.zip"
$packageUrl = "https://api.nuget.org/v3-flatcontainer/microsoft.artifactsigning.client/$clientVersion/microsoft.artifactsigning.client.$clientVersion.nupkg"
Invoke-WebRequest -Uri $packageUrl -OutFile $packagePath -UseBasicParsing
if ((Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -ne $clientSha256) {
    throw 'Artifact Signing client archive SHA-256 does not match the pinned release.'
}
$clientRoot = Join-Path $ToolsRoot "client-$clientVersion"
Expand-Archive -LiteralPath $packagePath -DestinationPath $clientRoot -Force
$dlibPath = Join-Path $clientRoot 'bin\x64\Azure.CodeSigning.Dlib.dll'
Assert-X64Pe $dlibPath
$runtimeConfig = Get-Content -LiteralPath (Join-Path $clientRoot 'bin\x64\Azure.CodeSigning.Dlib.runtimeconfig.json') -Raw | ConvertFrom-Json
if ($runtimeConfig.runtimeOptions.framework.name -ne 'Microsoft.NETCore.App') {
    throw 'Unexpected Artifact Signing client runtime framework.'
}
$runtimeVersion = [version]$runtimeConfig.runtimeOptions.framework.version
$runtimeChannel = '{0}.{1}' -f $runtimeVersion.Major, $runtimeVersion.Minor

# nethost resolves DOTNET_ROOT_X64 (then DOTNET_ROOT). An isolated x64 runtime
# avoids accidentally loading an ARM64 runtime into x64 SignTool on ARM runners.
$dotnetRoot = Join-Path $ToolsRoot 'dotnet-x64'
$installScript = Join-Path $ToolsRoot 'dotnet-install.ps1'
Invoke-WebRequest -Uri 'https://dot.net/v1/dotnet-install.ps1' -OutFile $installScript -UseBasicParsing
& $installScript -Channel $runtimeChannel -Runtime 'dotnet' -Architecture 'x64' -InstallDir $dotnetRoot -NoPath
$dotnet = Join-Path $dotnetRoot 'dotnet.exe'
Assert-X64Pe $dotnet
Set-BuildEnvironment 'DOTNET_ROOT_X64' $dotnetRoot
Set-BuildEnvironment 'DOTNET_ROOT' $dotnetRoot
$runtimeList = & $dotnet --list-runtimes
if ($LASTEXITCODE -ne 0 -or -not ($runtimeList -match ('^Microsoft.NETCore.App ' + [regex]::Escape($runtimeChannel) + '\.'))) {
    throw "The x64 .NET $runtimeChannel runtime required by Artifact Signing is unavailable."
}

Set-BuildEnvironment 'ELECTROBUN_WINDOWS_SIGNTOOL' $signtool
Set-BuildEnvironment 'ELECTROBUN_WINDOWS_SIGNING_DLIB' $dlibPath
Write-Host "Prepared Artifact Signing client $clientVersion with x64 SignTool and .NET $runtimeChannel."

if ($InstallAzureCli) {
    # The portable x64 CLI also runs on Windows ARM64 and avoids relying on
    # Azure CLI being preinstalled on a self-hosted runner. It needs no MSI/UAC.
    $azureCliVersion = '2.94.1'
    $azureCliSha256 = '105BAEC398C3D4026AEFCA78642D9023D2CD9973C1735986F729131742BDDF62'
    $azureCliArchive = Join-Path $ToolsRoot "azure-cli-$azureCliVersion-x64.zip"
    Invoke-WebRequest -UseBasicParsing -Uri "https://azcliprod.blob.core.windows.net/zip/azure-cli-$azureCliVersion-x64.zip" -OutFile $azureCliArchive
    if ((Get-FileHash -LiteralPath $azureCliArchive -Algorithm SHA256).Hash -ne $azureCliSha256) {
        throw 'Azure CLI archive SHA-256 does not match the pinned release.'
    }
    $azureCliRoot = Join-Path $ToolsRoot "azure-cli-$azureCliVersion"
    Expand-Archive -LiteralPath $azureCliArchive -DestinationPath $azureCliRoot -Force
    $azureCliBin = Join-Path $azureCliRoot 'bin'
    $azureCli = Join-Path $azureCliBin 'az.cmd'
    $azureCliInfo = & $azureCli version --output json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $azureCliInfo.'azure-cli' -ne $azureCliVersion) {
        throw 'Azure CLI installation verification failed.'
    }
    $env:PATH = "$azureCliBin;$env:PATH"
    if ($env:GITHUB_PATH) {
        [IO.File]::AppendAllText($env:GITHUB_PATH, "$azureCliBin`n", [Text.UTF8Encoding]::new($false))
    }
    Write-Host "Prepared Azure CLI $azureCliVersion for GitHub OIDC authentication."
}
