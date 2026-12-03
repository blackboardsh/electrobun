param([Parameter(Mandatory=$true)][string]$CommandFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
# Match the Actions pwsh shell contract; an explicit exit in the supplied script
# exits this process directly, and a final native exit code remains observable.
. $CommandFile
if (Test-Path variable:LASTEXITCODE) { exit $LASTEXITCODE }
