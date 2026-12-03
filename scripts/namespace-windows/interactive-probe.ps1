param([Parameter(Mandatory=$true)][string]$Configuration)
$ErrorActionPreference = 'Stop'
$config = Get-Content -LiteralPath $Configuration -Raw | ConvertFrom-Json
$output = Split-Path -Parent $Configuration
$result = [ordered]@{ nonce = $config.nonce; status = 'failed'; exitCode = 1 }
$form = $null
$bitmap = $null
$transcriptStarted = $false
$cursorSaved = $false
try {
    Start-Transcript -LiteralPath (Join-Path $output 'interactive.log') -Force | Out-Null
    $transcriptStarted = $true
    Add-Type -Path (Join-Path $output 'native.cs')
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $sessionId = (Get-Process -Id $PID).SessionId
    $result.context = [ordered]@{
        sessionId = $sessionId
        user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        interactive = [Environment]::UserInteractive
        nativeArchitecture = [NamespaceDesktopNative]::NativeArchitecture()
        windowStation = [NamespaceDesktopNative]::WindowStation()
        threadDesktop = [NamespaceDesktopNative]::ThreadDesktop()
        inputDesktop = [NamespaceDesktopNative]::InputDesktop()
        apartment = [Threading.Thread]::CurrentThread.ApartmentState.ToString()
    }
    if ($sessionId -eq 0 -or $sessionId -ne $config.sessionId -or -not [Environment]::UserInteractive) {
        throw 'Child did not enter the selected interactive session'
    }
    if ($result.context.windowStation -ne 'WinSta0' -or $result.context.inputDesktop -ne 'Default') {
        throw 'Selected session does not expose an unlocked default input desktop'
    }
    # Exercise explicit environment and cwd transfer without recording credentials.
    foreach ($item in $config.environment.PSObject.Properties) {
        [Environment]::SetEnvironmentVariable($item.Name, [string]$item.Value, 'Process')
    }
    Set-Location -LiteralPath $config.workingDirectory
    $result.environmentTransferred = $env:ELECTROBUN_NAMESPACE_PROBE_NONCE -eq $config.nonce
    $result.workingDirectoryTransferred = (Get-Location).Path -eq $config.workingDirectory
    if (-not $result.environmentTransferred -or -not $result.workingDirectoryTransferred) { throw 'Context transfer failed' }
    $result.screens = @([Windows.Forms.Screen]::AllScreens | ForEach-Object {
        @{ name = $_.DeviceName; primary = $_.Primary; bounds = $_.Bounds.ToString(); workingArea = $_.WorkingArea.ToString() }
    })
    $result.explorer = @((Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object SessionId -eq $sessionId) | ForEach-Object { @{ pid = $_.Id; sessionId = $_.SessionId } })
    $result.shellTrayPresent = [NamespaceDesktopNative]::FindWindowW('Shell_TrayWnd', $null) -ne [IntPtr]::Zero

    $form = New-Object Windows.Forms.Form
    $form.Text = 'Electrobun Namespace input probe'
    $form.ClientSize = New-Object Drawing.Size(480, 240)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.BackColor = [Drawing.Color]::FromArgb(17, 73, 149)
    $box = New-Object Windows.Forms.TextBox
    $box.Location = New-Object Drawing.Point(30, 40)
    $box.Size = New-Object Drawing.Size(410, 30)
    $button = New-Object Windows.Forms.Button
    $button.Text = 'Click using SendInput'
    $button.Location = New-Object Drawing.Point(30, 100)
    $button.Size = New-Object Drawing.Size(240, 40)
    $script:clickCount = 0
    $button.add_Click({ $script:clickCount++ })
    $form.Controls.Add($box)
    $form.Controls.Add($button)
    $form.Show()
    $form.Activate()
    [NamespaceDesktopNative]::SetForegroundWindow($form.Handle) | Out-Null
    $box.Focus() | Out-Null
    $deadline = (Get-Date).AddSeconds(10)
    while ([NamespaceDesktopNative]::GetForegroundWindow() -ne $form.Handle -or -not $box.Focused) {
        [Windows.Forms.Application]::DoEvents()
        if ((Get-Date) -gt $deadline) { throw 'Probe window could not acquire foreground keyboard focus' }
        Start-Sleep -Milliseconds 50
    }
    $expectedText = 'namespace-input-ok'
    [NamespaceDesktopNative]::TypeText($expectedText)
    $deadline = (Get-Date).AddSeconds(5)
    while ($box.Text -ne $expectedText) {
        [Windows.Forms.Application]::DoEvents()
        if ((Get-Date) -gt $deadline) { throw 'Real keyboard input did not reach the probe TextBox' }
        Start-Sleep -Milliseconds 50
    }
    $cursor = New-Object NamespaceDesktopNative+Point
    $cursorSaved = [NamespaceDesktopNative]::GetCursorPos([ref]$cursor)
    $buttonCenter = $button.PointToScreen((New-Object Drawing.Point(100, 20)))
    if ([NamespaceDesktopNative]::GetForegroundWindow() -ne $form.Handle) { throw 'Foreground changed before mouse input' }
    [NamespaceDesktopNative]::Click($buttonCenter.X, $buttonCenter.Y)
    $deadline = (Get-Date).AddSeconds(5)
    while ($script:clickCount -ne 1) {
        [Windows.Forms.Application]::DoEvents()
        if ((Get-Date) -gt $deadline) { throw 'Real mouse input did not click the probe button' }
        Start-Sleep -Milliseconds 50
    }
    $form.Refresh()
    [Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 200
    if ([NamespaceDesktopNative]::GetForegroundWindow() -ne $form.Handle) { throw 'Foreground changed before screenshot capture' }
    # Capture only our own client rectangle, never the full desktop.
    $origin = $form.PointToScreen((New-Object Drawing.Point(0, 0)))
    $bitmap = New-Object Drawing.Bitmap($form.ClientSize.Width, $form.ClientSize.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try { $graphics.CopyFromScreen($origin, [Drawing.Point]::Empty, $form.ClientSize) } finally { $graphics.Dispose() }
    $bitmap.Save((Join-Path $output 'interactive-probe.png'), [Drawing.Imaging.ImageFormat]::Png)
    $color = $bitmap.GetPixel(450, 210)
    $result.screenshotPixel = @{ red = $color.R; green = $color.G; blue = $color.B }
    if ($color.R -ne 17 -or $color.G -ne 73 -or $color.B -ne 149) { throw 'Screen capture did not contain the visible probe window' }
    $result.keyboardText = $box.Text
    $result.mouseClicks = $script:clickCount
    $result.status = 'passed'
    $result.exitCode = 0
    Write-Host 'Keyboard, mouse, screen capture, environment and working-directory probes passed.'
} catch {
    $result.error = $_.Exception.Message
    Write-Host "Interactive probe failed: $($_.Exception.Message)"
} finally {
    if ($cursorSaved) { [NamespaceDesktopNative]::SetCursorPos($cursor.X, $cursor.Y) | Out-Null }
    if ($bitmap) { $bitmap.Dispose() }
    if ($form) { $form.Close(); $form.Dispose() }
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
    $temporary = Join-Path $output 'interactive-result.pending.json'
    $result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination (Join-Path $output 'interactive-result.json') -Force
}
exit $result.exitCode
