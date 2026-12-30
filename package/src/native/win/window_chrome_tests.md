# Windows desktop checks

Build the wrapper for the architecture under test. Run the browser behavior
and menu integration harnesses against that DLL. Use a Windows 11 desktop for
the following checks and record OS, architecture, runtime and display scaling.

* **#726** Place a 175% secondary display above the primary display's top
  edge. Maximize a `hiddenInset` window and move it both ways with
  Win+Shift+Left/Right. Repeat by dragging to the other display's top edge.
  Check the first row of HTML remains visible without a caption or black band.
  Repeat with taskbar auto-hide on and off and the displays vertically reversed.
* **#660 / #661** Use an opaque native `overlay` window. Hover over maximize,
  select a Snap Layout and click an adjacent HTML button. Repeat on both
  displays at 80%, 100% and 150% page zoom. Compare the button rectangle
  divided by devicePixelRatio with the visible cutout. Test fullscreen and
  restore, then confirm hiddenInset still has no native buttons.
* **#565 / #474** Package a distinct icon and check the caption and Alt+Tab.
  Create a visible window with skipTaskbar, restore it, then toggle again.
  Check taskbar presence and Alt+Tab agree. Repeat with a hidden window.
* **#591** With two windows and setAutoHide enabled, focus a WebView2 input,
  press Alt, navigate by arrow keys, then dismiss with Escape. Repeat with
  a selection and with focus loss. Check an accelerator while hidden, Alt+Space,
  Alt+Tab, AltGr and menu replacement. Disable auto-hide and close one window.
  The surviving window must still route a menu command exactly once.

## #484 live resize comparison

From `package` in an MSVC developer shell with the WebView2 SDK installed, run
`node scripts/test-windows-webview2-window.mjs --resize-comparison`.
Use Node for the test runner. Bun 1.4.4 can hold a handle on the temporary
directory after the test completes, causing cleanup to fail.
First verify the symptom in an opaque native Electrobun window with a dark
document. Record the installed WebView2 version printed by the probe. Capture
screen video while repeatedly dragging the bottom right corner in and out.
Repeat in window A (windowed hosting), close it and repeat in B (a DComp
visual). Compare white frames and exposed edges after initial navigation.

In each window click the button, focus and type in the text field, scroll,
inspect the accessible name with Narrator, and repeat after a DPI transition.
The probe tests basic mouse and UI Automation routing only. It does not replace
the production host. Before changing hosting, also verify touch, IME, popups,
keyboard shortcuts, overlapping masked children and drag regions in the app.
