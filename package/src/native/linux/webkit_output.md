# Linux WebKitGTK document output

The WebKitGTK 4.1 backend advertises only bit 4, a PNG of the visible
WebView viewport. A mapped widget can report this capability while loading.
The document ticket and capture require a stable, committed document.

Hiding the widget or a parent unmaps the viewport. Capability and ticket
queries then return `unavailable` with zero outputs, so the host can skip
Save As. Capture also checks the mapping after the prompt. Remapping without
navigation preserves the ticket. Reloading the same URL invalidates it.

A covering window leaves the viewport mapped and stays out of the renderer's
snapshot. Core owns the destination and publishes the completed bytes under
the [output contract](../../core/API.md#webview-print-dialogs-pdf-and-snapshots).

## Why print and PDF are unavailable

* [WebKit's print dialog](https://webkitgtk.org/reference/webkit2gtk/stable/method.PrintOperation.run_dialog.html)
  runs a modal loop and starts printing on acceptance. A same-URL reload,
  renderer exit or view removal can happen during the dialog. The caller has
  no opportunity to check the document ticket between acceptance and submission.
  [WebKitPrintOperation](https://webkitgtk.org/reference/webkit2gtk/stable/class.PrintOperation.html)
  exposes no method to cancel that pending dialog.
* The same API provides no PDF byte sink. Configuring GTK's file printer
  requires an output URI. [WebKit's implementation](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/API/gtk/WebKitPrintOperation.cpp)
  resolves a printer by name or selects the default when no name is supplied.
  A name alone cannot prove the selected backend will only write a file.
  PDF export must avoid silent print submission, keep the destination in
  Core and preserve existing files.

Revisit print when the backend can separate the user's decision from
submission and bind the job to the original document. For PDF, require an
isolated renderer export with bounded bytes, no device submission and no
late publication after cancellation. Wrapping a viewport image in a PDF
would omit the content outside the viewport and lose document text.

## Regression coverage

From the repository root run
`dbus-run-session -- bash package/src/native/linux/tests/run_webkit_output.sh`
with WebKitGTK 4.1 development headers, Xvfb and xauth installed. The
in-memory page fixture checks guarded and immediate requests with and
without page settings. It verifies that rejecting an unsupported operation
leaves the output slot and any pending PNG intact. It hides and remaps the
widget and its parent separately, then checks the original ticket and decoded
pixels under occlusion. It also covers cancellation, navigation, process loss
and view retirement. No printer or destination file is required.
