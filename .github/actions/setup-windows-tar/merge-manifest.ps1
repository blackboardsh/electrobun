param(
    [Parameter(Mandatory=$true)][string]$InputManifest,
    [Parameter(Mandatory=$true)][string]$OutputManifest
)
$ErrorActionPreference = 'Stop'
# Apply the process-local UTF-8 declaration proposed upstream; do not change
# the runner's locale or code page: https://github.com/libarchive/libarchive/pull/3643
$document = [Xml.XmlDocument]::new()
$document.PreserveWhitespace = $true
$document.XmlResolver = $null
$document.Load($InputManifest)
if ($document.DocumentElement.LocalName -ne 'assembly' -or $document.DocumentElement.NamespaceURI -ne 'urn:schemas-microsoft-com:asm.v1') {
    throw 'Native tar has an unexpected embedded manifest root'
}
$namespaces = [Xml.XmlNamespaceManager]::new($document.NameTable)
$namespaces.AddNamespace('assembly', 'urn:schemas-microsoft-com:asm.v1')
$namespaces.AddNamespace('application', 'urn:schemas-microsoft-com:asm.v3')
$namespaces.AddNamespace('codepage', 'http://schemas.microsoft.com/SMI/2019/WindowsSettings')
$application = $document.SelectSingleNode('/assembly:assembly/application:application', $namespaces)
if (-not $application) {
    $application = $document.CreateElement('application', 'urn:schemas-microsoft-com:asm.v3')
    $null = $document.DocumentElement.AppendChild($application)
}
$settings = $application.SelectSingleNode('application:windowsSettings', $namespaces)
if (-not $settings) {
    $settings = $document.CreateElement('windowsSettings', 'urn:schemas-microsoft-com:asm.v3')
    $null = $application.AppendChild($settings)
}
$codepages = $settings.SelectNodes('codepage:activeCodePage', $namespaces)
if ($codepages.Count -gt 1) { throw 'Native tar manifest contains duplicate active code page settings' }
$codepage = $codepages | Select-Object -First 1
if (-not $codepage) {
    $codepage = $document.CreateElement('activeCodePage', 'http://schemas.microsoft.com/SMI/2019/WindowsSettings')
    $null = $settings.AppendChild($codepage)
}
$codepage.InnerText = 'UTF-8'
# Retain the complete existing DOM, including UAC, compatibility and long paths.
$document.Save($OutputManifest)
