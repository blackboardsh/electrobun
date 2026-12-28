# Display and window capture

Electrobun has no portable, user-mediated display stream API. V2 WebView
policy does not accept a display grant. The macOS WK policy accepts RPC only
and Windows and Linux currently return unavailable for policy installation.
Never fall back to a privileged bridge or a region capture loop.

## Existing boundaries

* In CEF, only device audio and video can reach camera and microphone consent.
  The media callback cancels requests with desktop, unknown, mixed or empty
  masks before checking bundled origins and cached decisions. The separate
  prompt callback denies captured-surface control, even in a combined request.
  These guards apply to callbacks received by Electrobun. They do not certify
  a browser's other capture paths.
* macOS Screen Recording access checks and settings apply to the app. They
  cannot establish a particular user's choice of source for a particular
  document. The Windows and macOS region APIs copy pixels.
* Linux's existing Wayland region API shares a single monitor portal session,
  uses PipeWire internally and shuts down with the host. It lacks independently
  stoppable per-document sessions and window selection. X11 pixel reads also
  lack picker mediation.

## Smallest candidate for a local WebView

First verify a backend where the engine owns both a fresh picker on every
request and the resulting MediaStream. A permission bit or the presence of
getDisplayMedia alone cannot establish that. Limit any initial integration to
a trusted bundled top-level document in a secure context with no untrusted
scripts or frames. Enforce origin, frame and committed-document identity
natively. No automatic backend fallback. Keep the feature unavailable where
the engine cannot enforce activation, source selection or revocation.

Invoke the browser picker synchronously from a trusted user action with
transient activation in the focused document. Never trigger from host RPC,
startup, synthetic events or a saved decision. Start video only, permit no
source preselection and reject unexpected tracks or unsupported surfaces.
Keep the stream in that document for local preview or use. Do not serialize
it into Core JSON, pass OS handles to the page or imply that an opaque ID
is a usable browser track.

Bind pending and active work to a view and document generation. Reject
overlapping requests. Provide visible sharing state and an explicit stop.
Stop all owned tracks and detach consumers once on stop, navigation start,
page retirement, renderer loss, view removal or provider revocation. Dispose
late picker results even when cancellation cannot dismiss the picker.
Track clones require independent cleanup. The backend must terminate the
source even if page cleanup never runs. A JS wrapper alone cannot guarantee
revocation after a stream has escaped to arbitrary scripts.

## Native work if browser mediation is inadequate

Investigate ScreenCaptureKit's system picker and stream on macOS, a
window-bound GraphicsCapturePicker and frame pool on Windows, and separate
ScreenCast portal sessions on Linux with explicit monitor or window
selection, parent window binding and no persisted choice. Each backend
needs a trusted user activation path, asynchronous cancellation, OS close
notifications, bounded frame ownership and idempotent teardown. Native
frames would still require a supported engine media-source adapter for a
WebView stream. Evaluate a native-only preview separately.

Use fake picker, track and consumer implementations first. Exercise denial,
cancellation, stale completions, navigation during selection, track end,
explicit stop, repeated teardown and a second request requiring fresh
consent. Require separate, explicitly authorized interactive validation of
the real picker, indicator and OS stop path before advertising support.
