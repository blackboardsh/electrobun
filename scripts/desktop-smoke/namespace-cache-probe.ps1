$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'namespace-cache-access.ps1') -Mode probe -CachePath $env:SMOKE_TOOLCHAIN_CACHE
if ($LASTEXITCODE -ne 0) { throw 'Desktop smoke cache access probe failed' }
