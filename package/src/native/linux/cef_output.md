# CEF viewport PNG on Linux

Query the view before offering a snapshot. The native backend supports
bit 4 for a live, windowed primary CEF browser. Capture requires a mapped
child window and a stable main document. A covering window is harmless.
Transparent windowless views, popups, page settings, print and PDF remain
unavailable. The [Core output contract](../../core/API.md#webview-print-dialogs-pdf-and-snapshots)
defines destination ownership and cancellation.

Each committed main document gets a new ticket, including a same-URL
reload. WebKitGTK and CEF share the counter so swapping renderers cannot
revive a ticket. Pending work also belongs to one browser and main frame.
Navigation, renderer loss, view retirement, explicit cancellation or agent
detachment invalidates the pending result. A 15-second deadline bounds the
wait for the renderer or worker. Chromium can finish a cancelled capture
internally. Its late reply cannot complete a retired request.

The trusted host uses [CEF's in-process observer](https://github.com/chromiumembedded/cef/blob/47dbc1d/include/cef_browser.h)
for one [Page.captureScreenshot](https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-captureScreenshot)
command with PNG and surface capture limited to the viewport. No script,
screen read, external debugging listener or renderer-supplied command is
involved. The observer is request-scoped. The pinned [CEF controller](https://github.com/chromiumembedded/cef/blob/47dbc1d/libcef/browser/devtools/devtools_controller.cc)
can keep the internal agent attached after the first capture.

The host checks the physical viewport against the 16,384-pixel side and
64-megapixel limits before submission. CEF lends the encoded reply to the
callback. The worker decodes a single bounded copy in place and checks the
image dimensions. Core validates the PNG structure, checksums and 32 MiB
limit before publishing. The renderer receives no output path.

## Native checks

Build the probes from the repository root with a staged Linux devkit and
the matching CEF vendor files. The first command also builds the malformed
reply and image bounds tests.

```sh
tests=package/src/native/linux/tests
out=$(mktemp -d)
bash "$tests/build_cef_output.sh" standalone "$out" package/vendors/cef
bash "$tests/build_cef_output.sh" wrapper "$out" package/dist
```

Execute in an isolated, networkless Linux container as an unprivileged
user. Mount the binaries, scripts and matching runtime trees. The scripts
create private Xvfb displays and fresh profiles. Both tests decode pixels
under an occluding window, replace the synthetic document at the same URL,
reject stale tickets and cancel in-flight captures.

```sh
bash "$tests/run_cef_output.sh" standalone "$out" package/vendors/cef
bash "$tests/run_cef_output.sh" wrapper "$out" package/dist
```
