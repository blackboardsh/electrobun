$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($env:ELECTROBUN_NAMESPACE_CACHE_STATE)) {
    throw 'The Windows cache access proof has no state file.'
}
& (Join-Path $PSScriptRoot 'windows-cache.ps1') -Mode probe -StateFile $env:ELECTROBUN_NAMESPACE_CACHE_STATE
if ($LASTEXITCODE -ne 0) { throw "Windows cache access proof exited with $LASTEXITCODE" }
