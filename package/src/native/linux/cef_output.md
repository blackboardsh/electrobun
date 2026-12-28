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

Starting a main-frame navigation immediately retires the ticket and any
pending capture. A denied request, precommit abort or attachment download
can leave the original page visible without another
[load start or end](https://github.com/chromiumembedded/cef/blob/47dbc1d/include/cef_load_handler.h).
Once loading stops, the host can obtain a new ticket only if the previously
loaded document survived in the same main frame with the same nonzero
[navigation completion time](https://github.com/chromiumembedded/cef/blob/47dbc1d/include/cef_navigation_entry.h).
A replacement commit or renderer exit discards that evidence. A late
error cannot issue a ticket, and a [failed committed load](https://github.com/chromiumembedded/cef/blob/47dbc1d/libcef/browser/browser_contents_delegate.cc#L532-L542)
cannot become ready through its final load callback. Recovery grants no
resource access. If survival cannot be established, output waits for a
new successful load.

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

With Docker, a staged devkit and the matching CEF vendor directory, run
all three browser checks from the repository root with one command.

```sh
bash package/src/native/linux/tests/verify_cef_isolated.sh package/dist
```

Only the runtime image build uses the network. The CEF resource test,
standalone capture test and wrapper test each use a private display and
profile in a read-only container with no external network interface.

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

## Optional retention comparison

Use the same wrapper binary and container with Python 3 and read access
to the test processes in `/proc`. Run the pixel checks first. Redirect
stdout on the host when using a read-only container.

```sh
(cd "$tests" && python3 -B -m unittest -q test_cef_output_retention)
python3 -B "$tests/cef_output_retention.py" "$out" package/dist --pairs 2
```

Two pairs launch fresh processes in control, capture, capture, control
order and usually need about two minutes. Each trial uses a covered
320×240 view, a stable document ticket and the same 64 scheduled actions.
Only capture trials request PNGs. They check one worker callback per
action and the PNG dimensions without decoding the pixels again.

The JSON includes raw browser, renderer and whole app subtree samples at
baseline, after one and 64 actions, at least 16.5 seconds after the last
submission, after view removal and after CEF shutdown. Completed tokens
must tolerate cancellation without a second callback. Each sampled process
must exit. This checks observable behavior across the 15-second observer
deadline without instrumenting the wrapper.

`pairedDeltas` subtracts each trial's baseline, then subtracts the control
change from the capture change. `oneToMany` isolates subsequent growth
and `manyToDrained` shows changes during the deadline wait. Prefer PSS
for whole app memory because summing RSS counts shared pages repeatedly.
Restricted counters appear as `null`. These measurements include CEF,
the compositor and allocator caches. They cannot isolate the internal
DevTools agent or establish a leak on their own.
