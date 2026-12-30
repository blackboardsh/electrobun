# Additive desktop Core ABI

Existing entry points keep their current ownership and error conventions. SDKs
supporting older Core libraries must resolve new symbols optionally and report
an unavailable capability if the symbol is missing. Privileged entry points are
for the trusted host. Never forward native pointers, process-wide registries or
arbitrary command names to web content.

## WebView creation permissions

Call `setNextWebviewAllowedProtocols(views, appData)` immediately before
`createWebview` on the same OS thread, after preparing all arguments.
Each create attempt consumes that thread's settings even on failure. Without
a setter call, the defaults allow `views://` and deny `appdata://`. A wrapper
without the setter can only create views with those defaults. Use matching
Core and native wrapper versions for concurrent creation.

## Native WebView lifecycle

```c
uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t webviewId));
uint32_t electrobunReadWebviewLifecycleEvent(uint32_t webviewId, uint8_t *dst,
    uint32_t capacity, uint32_t *out_length);
uint32_t electrobunGetWebviewLifecycleState(uint32_t webviewId, uint8_t *dst,
    uint32_t capacity, uint32_t *out_length);
```

Install one host wake handler **before creating views**. An older Core or native
wrapper may lack this capability. Return unavailable in that case. Late
registration can miss events, including all signals from an existing view.
Only native main-document callbacks enter this stream. Page messages, legacy
events, same-document history and SDK callbacks cannot drive its transitions.
Lifecycle notifications are observations and cannot authorize privileged RPC.

The wake is serialized on a producer thread and may run during creation.
Schedule a drain by ID on the host loop, also draining once after associating
a newly created ID with its SDK object. Keep the callback fast and never wait
on the UI thread. Registering the same function is idempotent. Replacing or
removing it clears queued events and snapshots and waits for another thread's
in-flight wake. Detaching inside a wake does not wait for itself. Unregister
before unloading callback code or Core and ignore posted wakes after teardown.

Read into a reusable caller-owned 32,768-byte buffer. Each ok result contains
one UTF-8 JSON object of *out_length bytes without a NUL terminator. A null
destination with zero capacity probes the size. A short read returns
buffer_too_small with the required size, leaving the event queued. Drain until
would_block for a live view or invalid_handle for an unknown or removed view.
Reading without a handler returns unavailable. History holds up to 32 events
per view and 256 overall, including removed views. Overflow evicts oldest
events, even between a probe and a read. A sequence gap means the history
is incomplete. Do not reconstruct missing transitions.

```json
{"webviewId":7,"sequence":2,"navigationId":1,"documentEpoch":1,"phase":"committed","url":"views://app/index.html","code":0,"reason":""}
```

- sequence is a positive per-view counter. navigationId identifies an attempt.
  A started navigation can emit redirected events, commit once (committed),
  then finish (finished). failed or cancelled can also end a provisional load.
  A new start cancels an active load with reason superseded. A blocked request
  receives a separate ID and leaves the active load intact.
- documentEpoch starts at zero and advances on each observed main-document
  commit, including a reload of the same URL. Counters are 64-bit and scoped
  to one subscription.
- renderer-gone and destroyed have navigationId zero. Both cancel an active
  attempt first. After renderer-gone the stream accepts only destruction.
  Remove the view, create a replacement with a fresh ID, and reapply trusted
  host settings. Core never silently replays requests or privileged state.
  Removal queues destroyed before releasing the native handle.
- code is a signed 32-bit native status, an HTTP status when supplied on
  success, or zero when unknown. reason is a diagnostic category. URL and
  reason may be empty, including for invalid UTF-8 or input beyond 4096 and
  256 bytes respectively. Never treat these strings as verified origins.

### Current lifecycle state

Resolve `electrobunGetWebviewLifecycleState` independently of the event API.
It copies a snapshot for a late observer or after a sequence gap. It never
consumes events, queues a wake or queries the renderer. Only transitions
accepted during the current wake subscription count. Installing a handler
cannot recover earlier commits.

```json
{"webviewId":7,"sequence":5,"navigationId":2,"documentEpoch":1,"loading":true,"rendererGone":false,"committedURL":"views://app/index.html"}
```

The snapshot uses the event reader's UTF-8 JSON buffer and size conventions,
including the 32,768-byte maximum. A probe or short buffer reports the size
at that instant. State can change before a retry. Pass a nonzero ID and a
valid `out_length`. A null destination requires zero capacity. Invalid
arguments return invalid_argument. Without a wake handler the call returns
unavailable. While subscribed, an unknown or removed view returns invalid_handle
even if destroyed is still queued. A live view with no accepted event returns
would_block. These errors set the output length to zero when supplied.

- sequence identifies the latest accepted transition, even if its event was
  drained or evicted. A consumer using the snapshot as its baseline can skip
  events through that sequence for the same view and subscription.
- loading is true for an active provisional or committed load. navigationId
  identifies that load and is zero when idle. A blocked request never takes
  over the active ID.
- committedURL holds the URL of the last observed main-document commit. It
  stays unchanged during starts, redirects, blocked attempts, failures and
  cancellations. Core stores up to 4096 bytes per view for this field. If
  the commit URL is unavailable, oversized or invalid UTF-8, the field becomes
  empty and the epoch still advances. Before the first commit the URL is
  empty and documentEpoch is zero.
- rendererGone clears the URL and active load, keeps documentEpoch and
  stays true until removal or subscription reset. The snapshot cannot
  reflect same-document history changes or establish a trusted origin.

## Spark navigation guard

```c
uint32_t electrobunSetWebviewNavigationGuard(uint32_t id, const char *rulesJSON,
    uint32_t (*guard)(uint32_t id, const char *url));
```

Spark uses this optional hook on the UI thread immediately after creating
an empty sandboxed view. It consumes the same one-time configuration slot
as document-scoped policy. Pass a normalized JSON array of up to 128 glob
strings without JSON escape sequences, or `[]`. The guard must remain valid
for the lifetime of the view, run on any thread and return nonzero to allow
a URL. It cannot call back into the renderer or guest. A navigation requires
both guard approval and the current rules. Replacing the rules leaves the
guard intact. Only start loading content after success. Remove the empty
view on failure, including unavailable. This hook supplies no capabilities.

## Document-scoped WebView policy

```c
uint32_t electrobunConfigureWebviewPolicy(uint32_t id, const char *policyJSON,
    void (*wake)(uint32_t webviewId));
uint32_t electrobunReadWebviewRequest(uint32_t id, uint8_t *dst,
    uint32_t capacity, uint32_t *out_length);
uint32_t electrobunReplyWebviewRequest(uint32_t id, uint64_t requestId,
    bool success, const char *resultJSON);
```

Create an empty sandboxed view in the desired session with URL `""`, no
custom preload, and the existing valid 32-byte key. Configure it once before
issuing any navigation command. Only load the intended page on ok. On failure
remove the empty view. Never retry with a privileged legacy bridge. Use a new
view to change policy or session. Remote Spark content stays unprivileged.

```json
{"origin":"https://app.example.org","methods":["getTheme"],"grants":["camera"]}
```

The host chooses one exact lowercase ASCII origin under HTTPS or views.
Optional nondefault ports are allowed on HTTPS. Wildcards, credentials, paths,
duplicate names and unknown fields are invalid. Supply at least one method
or grant. Methods are unique, at most 64 names of 1–64 characters from ASCII
letters, digits and `_.-`. Browser grants are camera, microphone and
geolocation and only permit the normal consent flow. A grant does not imply
OS access. Input is a NUL-terminated UTF-8 JSON object of at most 8192 bytes.
Any unsupported requested feature fails the whole installation with
unavailable. Backends without trustworthy document and frame provenance
cannot enable this contract. A URL or a page-provided token alone is
insufficient.

Native main-frame navigation starts revoke both queued and outstanding work.
Failed loads, cancellation, renderer loss and teardown revoke it too.
Blocked requests leave the current document intact. Only a matching main
document commit followed by native confirmation of its security origin can
activate a new epoch. This runs independently of lifecycle subscriptions.
The native wrapper must bind its epoch to the actual document at commit and
check that document again at final delivery. Legacy page events, host socket
credentials and internal bridge calls cannot activate the policy.

Provide a wake when enabling RPC. It runs on the producer thread, without
locks. Post a drain by view ID, return promptly and keep the callback alive
until view removal. Repeatedly read into caller-owned 65,536-byte storage
until would_block. A short buffer returns buffer_too_small and the required
size without consuming. One ok read returns one JSON object without a NUL.

```json
{"webviewId":7,"requestId":1,"documentEpoch":2,"origin":"https://app.example.org","method":"getTheme","params":null}
```

Request IDs are globally unique within Core. Epochs belong to this policy,
independently of lifecycle counters. Both are positive and at most 2^53−1.
An expired request cannot be read or answered. The host remains responsible
for cancelling application work already started and for validating method
arguments. Answer each consumed request once with a JSON result or error.
Delivery is attempted once, even on a native failure. JSON params and results
are limited to 32,768 bytes and 64 nested containers. Per-view backpressure
returns would_block at 32 unanswered requests or 256 KiB of unread data.
A renderer exit closes the queue. Remove and recreate the view to recover.

## Host images

```c
uint32_t electrobunImageCreate(const uint8_t *rgba, uint32_t length,
    uint32_t width, uint32_t height, uint32_t scale, uint32_t *out);
uint32_t electrobunImageDecode(const uint8_t *encoded, uint32_t length,
    uint32_t maxEdge, uint32_t scale, uint32_t *out);
uint32_t electrobunImageInfo(uint32_t id, uint32_t *out3);
uint32_t electrobunImageTransform(uint32_t id, uint32_t op, uint32_t x,
    uint32_t y, uint32_t w, uint32_t h, uint32_t *out);
uint32_t electrobunImageCopy(uint32_t id, uint32_t format, uint32_t quality,
    uint8_t *dst, uint32_t capacity, uint32_t *used);
typedef uint32_t (*ImageBytesSink)(void *context, const uint8_t *bytes, uint32_t length);
uint32_t electrobunImageCopyTo(uint32_t id, uint32_t format, uint32_t quality,
    void *context, ImageBytesSink sink);
uint32_t electrobunImageRelease(uint32_t id);
uint32_t electrobunSetTrayNativeImage(uint32_t trayId, uint32_t id);
uint32_t electrobunWriteClipboardImage(uint32_t id);
```

Use these synchronous calls only in a trusted desktop host. Keep image IDs out of
guest code and RPC. Inputs are borrowed for the call. Supply separate writable
output storage. A successful create, decode or transform returns an immutable,
nonzero process-local ID. Release it exactly once before unloading Core. A
released ID returns invalid_handle. Concurrent work that already acquired the
image can finish. Serialize tray changes with all other tray operations.

**Raw images** use tightly packed, top-down, straight-alpha RGBA8. Width and
height are physical pixels. Scale is an integer from 1 through 16000 in
thousandths (1000 means 1×). Info returns width, height and scale in order.
Limits are 8192 per side, 16,777,216 pixels per image, 256 public handles,
256 MiB of live Core pixels including retained tray images and temporary
JPEG mattes, and 32 MiB per encoded input or output. Codec workspace, caller
buffers and platform-owned tray copies are additional. Exceeding a size limit
on input returns invalid_argument. Allocation and registry exhaustion return
failed.

**Transform** produces an independent image. Op 1 resizes to exactly w by h
using bilinear interpolation with premultiplied alpha. Set x and y to zero.
Op 2 crops a positive rectangle fully contained in the source, with x and y
measured from the top left. Both preserve scale. Op 3 uses w as a new scale
and requires x, y and h to be zero. It resamples to preserve logical size,
rounding each physical dimension to the nearest pixel with a minimum of one.

**Codecs** are optional desktop wrapper capabilities. Raw creation, RGBA
copy, info, transforms and release work without them. Before the desktop
host loads its wrapper, or if a required native symbol is absent, codec
operations return unavailable. Keep large synchronous work off the UI thread.
Decode accepts PNG and JPEG bytes, never a path or URL. Core validates the
PNG envelope and checks JPEG frame dimensions, first scan header and final
end-of-image marker. JPEGs with trailing data are rejected. The original
dimensions must fit the limits even when requesting a thumbnail. Set maxEdge
to zero for full size or 1 through 8192 to fit within a square without
enlarging. Platform decoders may apply orientation and round differently.
Unsupported variants and corrupt contents may fail in the codec.

Copy format 1 returns RGBA8, 2 PNG and 3 JPEG. Pass quality zero for RGBA8 or
PNG and 1 through 100 for JPEG. JPEG composites over white. Probe with a null
destination and zero capacity. A short buffer returns buffer_too_small with
the required length in used. Use a bounded retry if the size changes. Each
encoded call invokes the platform encoder, so reuse a suitably sized buffer
when possible. Copy bytes only on success.

**Single-pass copy** uses the optional electrobunImageCopyTo with the
same formats and quality. Supply both a non-null context and sink. On success,
the sink runs exactly once on the calling thread with a borrowed immutable
span. Copy it before returning. The sink may reenter Core and release the
source ID. Return zero for success or a Core status to propagate failure.
Discard tentative output on any final error, including a codec reporting an
error after delivery. No callback or buffer is retained. Resolve this symbol
independently and use electrobunImageCopy when absent.

**Tray and clipboard** support is optional per operation. A successful tray
assignment retains its image through hide/show and public release. Replacing
it with a path or another image, or removing the tray, drops that reference.
Set the image after creating the tray. Clipboard write publishes PNG using the
existing multi-format clipboard service. Read PNG with that service and call
decode, or include PNG bytes from copy in a multi-format write.

## Multi-format clipboard

```c
uint32_t electrobunWriteClipboard(const char *text, const char *html,
    const uint8_t *png, uint32_t pngLength,
    const char *const *files, uint32_t fileCount);
uint32_t electrobunReadClipboard(uint32_t format, uint8_t *dst,
    uint32_t capacity, uint32_t *outLength);
```

These synchronous operations are for the trusted host. Never automatically
expose the clipboard, particularly file paths, through a page or guest RPC.
Treat returned markup and paths as untrusted data. Reading a list does not
grant access to files. No clipboard operation opens or resolves the files.

Write at least one format. Supply a null pointer for each omitted format and
zero for the corresponding count or byte length. Empty text is distinct from
omitting text. Pointers are borrowed only until return. Core validates all
inputs before calling the native publisher once. Missing support for the
combination returns unavailable. Avoid sequential fallback writes, which
replace each other. Native failures during publication can still leave the
clipboard changed. The existing text and PNG entry points remain available.

Read exactly one format per call. Format and size limits are as follows.

| Format | Input | Output |
| --- | --- | --- |
| 1 | UTF-8 text up to 4 MiB, NUL-terminated | UTF-8 bytes |
| 2 | UTF-8 HTML fragment up to 4 MiB, NUL-terminated, plus plain text fallback | UTF-8 fragment |
| 4 | Encoded PNG up to 32 MiB, dimensions up to 16,384 and at most 67,108,864 pixels | Encoded PNG |
| 8 | 1–64 absolute UTF-8 file paths, NUL-terminated, at most 128 KiB each and 1 MiB total | UTF-8 JSON array of paths, at most 6 MiB |

Core validates PNG chunk framing, dimensions, checksums and required headers
without decoding pixel data. Return unavailable for absent formats or a
missing optional wrapper API. A null destination with zero capacity probes
the current size. On buffer_too_small, *outLength gives the required byte
count and the buffer stays untouched. On ok, exactly *outLength bytes are
valid in caller storage with no trailing NUL. Empty text can return ok and
zero. Discard outputs on other errors. Each call reads the current clipboard,
which can change between calls. Bound retries for growing data.

## Host-controlled WebView downloads

```c
uint32_t electrobunConfigureWebviewDownloads(uint32_t view, void (*wake)(uint32_t));
uint32_t electrobunReadWebviewDownload(uint32_t view, uint8_t *dst,
                                       uint32_t capacity, uint32_t *out_length);
uint32_t electrobunControlWebviewDownload(uint32_t view, uint32_t download_id,
                                          uint32_t action, const char *destination);
```

Configure once on a newly created empty view before navigating. Wait for
success before loading content. Unsupported engines return unavailable.
The host must remove the view on setup failure if it requires preflight.
Unconfigured views retain legacy behavior. Navigation guards and strict
policies exclude this API and block downloads. Keep file selection and
control in trusted host code. A suggested filename and URL are untrusted.

The wake callback must remain valid until view removal. It may run on a
native UI thread. Schedule a single consumer to drain records until
would_block and return promptly. A null destination buffer with zero
capacity probes the next size. A short buffer returns buffer_too_small
and pins that record. One successful read returns one UTF-8 JSON object
of at most 256 KiB, without a trailing NUL.

```json
{"webviewId":7,"downloadId":1,"phase":"requested","canPause":false,"canResume":false,"receivedBytes":0,"totalBytes":-1,"url":"https://app.example.org/report","filename":"report.txt","destinationPath":"","errorMessage":""}
```

A download ID belongs to one view. A total of −1 means unknown. Missing
strings are empty. The host has 30 seconds to answer a requested event.
No file is written before approval. Pass action 1 with a NUL-terminated
absolute UTF-8 file path of at most 16 KiB. Existing files are never
silently overwritten. A denied selection can be retried while pending.
Use a null path with action 2 to cancel, 3 to pause or 4 to resume.
Check canPause and canResume on the latest record. Unsupported actions
return unavailable. Concurrent controls for one ID can return would_block.

A successful approval initiates a transfer. Watch for started, progress
and paused snapshots followed by completed, cancelled or failed. Terminal
records can also arrive before start on cancellation or failure. Use
destinationPath on completed for the actual final path. Progress and
paused snapshots may coalesce. Each view admits 16 concurrent requests
including unread terminal records. A full queue refuses new requests.
Removing a view invalidates its IDs and discards unread events.

## Network settings for a named native session

```c
uint32_t electrobunConfigureSessionNetwork(const char *partition, const char *json);
uint32_t electrobunReadSessionNetwork(const char *partition, uint8_t *dst,
                                     uint32_t capacity, uint32_t *out_length);
```

Configure a fresh partition **before** creating any views or using cookies
or storage. Use a name of 1–48 lowercase ASCII letters, digits, hyphens or
underscores beginning with a letter, optionally prefixed with `persist:`.
The names `default`, `private` and `system` are reserved. Configuration lasts
until process exit. Core denies reconfiguration, late configuration and
CEF use of a configured session. Core accepts up to 32 configurations
and remembers 256 other distinct eligible partition names. After that
history overflows it refuses new configuration. Legacy sessions keep
working.

Pass a NUL-terminated UTF-8 JSON object of at most 32,768 bytes. Include
a proxy, one or more rules, or both. Only create a view after setup
succeeds. An unsupported combination returns unavailable. Some engines
can only apply a proxy. Check the view creation result as well.

```json
{
  "proxy":"http://proxy.test:8080",
  "rules":[
    {"origin":"https://app.test","method":"GET","action":"observe"},
    {"origin":"https://ads.test","action":"block"},
    {"origin":"https://api.test","action":"setHeader","name":"X-Electrobun-Client","value":"desktop"}
  ]
}
```

The proxy requires an HTTP endpoint with explicit port 1–65535. Credentials,
bypass lists and TLS overrides are unsupported. Engine or OS exemptions
may still apply. Rules apply to requests exposed by the native engine.
They do not enforce a network perimeter for other application traffic.

The first matching rule wins, in input order, up to 64 rules. Origins
match exactly, with HTTP or HTTPS, lowercase ASCII DNS or dotted decimal
IPv4, and an optional nondefault port. Omit the path, query and fragment.
An omitted method matches all methods. Otherwise use GET, HEAD, POST,
PUT, PATCH, DELETE or OPTIONS. Header replacement requires HTTPS and
either X-Electrobun-Client or X-Electrobun-Channel. Use only public
labels of 1–64 ASCII letters, digits, dots, hyphens or underscores.
Never place credentials in these labels.

Read a cumulative snapshot in rule order, for example
`{"matches":[2,0,3]}`. Each count saturates at 2^53−1. A null entry means
measurement is unavailable. Counts may advance independently during a
read. No request URLs, headers or bodies are returned. A 2,048-byte
caller-owned buffer suffices. Short buffers return buffer_too_small and
the current required length excluding a terminator. Pass null with
capacity zero to probe. The size may change before a subsequent read.

## Window enumeration

```c
uint32_t electrobunListWindowIds(uint32_t *ids, uint32_t capacity, uint32_t *out_count);
```

This synchronous operation may run on any host thread. The caller owns both
outputs and supplies separate writable storage. Capacity counts uint32_t
elements. A missing count pointer or a null array with positive capacity returns
invalid_argument. Core retains neither pointer.

- On ok, read the first *out_count* IDs, in ascending numeric order. The
  registry includes hidden, minimized, GPU and browser windows created through
  this Core instance. It excludes pending native creation, OS-owned dialogs,
  other processes and windows already removed before close notification.
- On buffer_too_small, *out_count* is the required capacity and the array
  remains untouched. A null array with zero capacity is a size probe and
  succeeds for an empty registry. Prefer a small local buffer for the first call.
  Retry if the number of windows grew, with a finite retry limit.
- Each call takes a fresh snapshot under the registry lock and sorts after
  unlocking. Each ID is borrowed. A window can close before the next call.
  Enumeration neither retains windows nor reports focus or stacking order.
  Hosts with guest-local IDs must map and filter the results by owner.

## Window controls

```c
uint32_t electrobunSetWindowContentLimits(uint32_t id, double min_width, double min_height,
                                         double max_width, double max_height);
uint32_t electrobunSetWindowResizable(uint32_t id, bool enabled);
uint32_t electrobunSetWindowParent(uint32_t child, uint32_t parent, bool modal);
```

Limits apply to content in logical units. Each call replaces all four values.
Zero removes the application limit on that dimension. Values must be finite
and between 0 and 1,000,000 inclusive. A nonzero maximum cannot be smaller
than its minimum. Native limits and pixel rounding still apply.
Resizability controls interactive user resizing independently of these limits.

Set a nonzero owner ID for a child, or pass parent zero and modal false to
detach. Set up a hidden child before showing it to avoid briefly displaying
a modeless window. The relationship is transient ownership between top-level
windows. Closing an owner detaches its surviving children. Closing a focused
child allows the wrapper to restore focus to its surviving visible owner.
Only a visible modal child blocks interaction with the owner. A hidden modal
child still reserves its owner's modal slot until detached or closed.

Core returns invalid_handle for pending or closed windows and invalid_argument
for cycles or a modal child without an owner. A second modal child on the same
owner or an overlapping parent change returns would_block. Retry after the
transition finishes or the existing modal child detaches. Do not spin in a
native callback. Native UI dispatch can synchronously run application code.

Each optional wrapper export inserts Native after electrobun in its name and
takes a borrowed pointer immediately before each window ID. A detached owner
uses a null pointer and ID zero. The wrapper must check pointer and ID together
on its UI thread before use, preserve the old relationship on failure, and
handle visibility, detachment and focus locally. No registry lock is held
during native dispatch. Missing operations return unavailable.

## Status codes

New status-returning operations use the unsigned 32-bit values in
[api.zig](api.zig). Never reinterpret a failure as an empty result or read the
legacy global last error to determine an operation's status.

| Value | Meaning |
| --- | --- |
| 0 ok | The synchronous operation succeeded, or an asynchronous start was accepted. |
| 1 unavailable | The current platform, backend or Core lacks this capability. |
| 2 denied | OS or host policy prevented access. |
| 3 cancelled | The user dismissed the operation or cancellation won the completion race. |
| 4 failed | The operation failed for another reason. Treat unknown future codes as failures. |
| 5 invalid_argument | A parameter violates the contract. |
| 6 invalid_handle | An identifier is unknown, stale or belongs to a different owner. |
| 7 buffer_too_small | Retry with the reported capacity. |
| 8 would_block | No progress is possible until readiness changes. |
| 9 closed | A valid resource has reached its end and still needs release. |

## Rules for future asynchronous operations

Window enumeration creates no asynchronous resources. Apply the following
rules when adding an asynchronous API.

- Issue a nonzero opaque uint64_t handle scoped to its owner and kind.
  Validate both on use and prevent stale handles from referring to subsequent
  allocations. Preserve all 64 bits in bindings. Existing window, tray and
  view IDs keep their existing widths.
- Borrow input buffers for the call only. Copy any input needed after return.
  Document the release operation for transferred payloads. Borrowed callback
  data expires on callback return, so queued callbacks must own their data.
- A rejected start returns a status immediately without a callback or handle.
  An accepted start publishes the handle before dispatching events on the
  owner's event queue. Preserve order per handle. Never run user code while
  holding registry locks.
- Exactly one terminal result wins between completion and cancellation.
  Cancellation requests are idempotent while pending. Ignore late results,
  release their storage and stop producing events after the terminal result.
  Deliver prior events first. Do not infer ordering across unrelated handles.
- Release once after terminal delivery. On owner teardown invalidate its
  handles, cancel pending work, reclaim outstanding payloads and suppress
  callbacks into the destroyed owner. A vetoed quit keeps the owner alive.

## Power, desktop lock and idle sleep

```c
uint32_t electrobunGetPowerState(uint32_t *available, uint32_t *flags, uint32_t *batteryPercent);
uint32_t electrobunSetPowerEventHandler(
    void (*handler)(uint32_t event, uint32_t available, uint32_t flags, uint32_t batteryPercent));
uint32_t electrobunAcquireSleepInhibitor(uint32_t kind, const char *reason, uint64_t *outToken);
uint32_t electrobunReleaseSleepInhibitor(uint64_t token);
uint32_t electrobunReleaseAllSleepInhibitors(void);
```

These optional functions return Core status codes. Snapshot outputs must be
non-null. Use them only on success. Missing support returns `unavailable`.
Check each bit in `available` before interpreting values. Unavailable fields
are zeroed. For example, zero percent is meaningful when bit 8 is present.

| Mask | Meaning when present in `available` |
| --- | --- |
| 1 | Bit 1 of `flags` selects external power when set, battery when clear |
| 2 | Bit 2 of `flags` indicates a battery is present |
| 4 | Bit 4 of `flags` indicates charging |
| 8 | `batteryPercent` is an integer from 0 through 100 |
| 16 | Bit 16 of `flags` indicates a locked desktop session |
| 32 | The backend supports sleep and wake notifications |

Register a single process-wide handler, then get the initial snapshot.
Event 0 carries changed state, including lock and unlock. Event 1 reports
impending sleep, and 2 reports wake. State and event support vary by platform.
Core suppresses the initial sample and repeated states. Consecutive identical
sleep or wake signals produce only one transition, even across state changes.
A repeated signal with fresh state still delivers event 0. Native signals drive
updates without polling. Copy the values to a queue and return immediately
from the native UI callback. Serialize registrations on the app owner and
pass NULL to detach before unloading.

Acquire kind 1 for idle system sleep or kind 2 for idle system and display
sleep. These scoped requests do not override explicit sleep or lock. Pass a
nonempty NUL-terminated UTF-8 reason of at most 255 bytes. SDKs reject embedded
NULs. Release each nonzero opaque token when its work ends, including on error.
A release consumes the token even if native cleanup reports failure. Reusing a
token returns `invalid_handle`. At 64 outstanding requests, acquisition returns
`would_block`. Require support for all three inhibitor calls before acquiring.

The app owner should finish outstanding calls and release all remaining
inhibitors before unloading Core. Only the owner should call release-all.
Core also releases pending requests during shutdown. Native wrappers export
`getPowerState`, `setPowerEventHandler`, `acquireSleepInhibitor` and
`releaseSleepInhibitor` using the matching signatures. The wrapper delivers a
synchronous event 0 baseline on successful registration. It serializes all
callbacks and synchronous detach on the UI thread. Native acquire returns a
private nonzero handle on success only. Native release consumes that handle
exactly once. Core owns the public token registry and bulk cleanup.

## System appearance

```c
uint32_t electrobunGetSystemAppearance(uint32_t *available, uint32_t *flags, uint32_t *accentRGBA);
uint32_t electrobunSetSystemAppearanceChangeHandler(
    void (*handler)(uint32_t available, uint32_t flags, uint32_t accentRGBA));
```

These optional calls return Core status codes. Supply three non-null outputs
and use them only on success. The snapshot reads system preferences without
subscribing, independent of any app theme override. Missing platform support
returns `unavailable`. Individual fields can be unknown even on success.

| Bit in `available` | Field | Value when available |
| --- | --- | --- |
| 1 | Color scheme | Bit 1 in `flags` set for dark, clear for light |
| 2 | Accent | `accentRGBA` in straight-alpha sRGB, 0xRRGGBBAA |
| 4 | High contrast | Bit 4 in `flags` |
| 8 | Reduced motion | Bit 8 in `flags` |

Unavailable fields are zeroed. Check availability before interpreting a zero.
Register one process-wide handler, then read the initial snapshot. Core emits
only changed values, including changes in availability. Native notifications
drive this API without polling. Enqueue the three values from the native UI
thread for processing on the app loop. Serialize registration changes on the
owner and pass NULL to detach before unloading. A failed change preserves the
prior registration.

The native wrapper exports `getSystemAppearance` and
`setSystemAppearanceChangeHandler` with matching signatures. The wrapper
serializes observer installation, delivery and synchronous removal on the UI
thread. Successful installation sends a synchronous baseline which Core
suppresses. Failed installation sends nothing.

## Display snapshots, change events and geometry

```c
uint32_t electrobunCopyDisplayJSON(uint32_t primary_only, uint8_t *bytes,
    uint32_t capacity, uint32_t *out_length);
uint32_t electrobunSetDisplayChangeHandler(void (*wake)(void));
uint32_t electrobunBestDisplay(const double *displays, uint32_t count,
    const double *rect, uint32_t *out_index);
uint32_t electrobunLogicalToPhysical(const double *display,
    const double *logical, double *pixels);
uint32_t electrobunPhysicalToLogical(const double *display,
    const double *pixels, double *logical);
```

Set `primary_only` to 0 for the existing display array or 1 for the primary
display object. On success the caller owns exactly `*out_length` UTF-8 JSON
bytes without a terminator. Try a 4 KiB buffer first. A null buffer with zero
capacity probes the size. Short buffers return `buffer_too_small` and the
required length, leaving the buffer untouched. Every retry reads a new
snapshot. Limit retries and reject sizes above 1 MiB. Core releases the
wrapper string through the same wrapper's `freeDisplayJSON`, even on size
probes and errors. Older wrappers lacking this release function return
`unavailable` before allocation. Legacy getter ownership is unchanged.

Register one process-wide wake handler once the native UI loop is running.
Registration itself sends no initial event. Register first, then take a
snapshot. A wake on the UI thread means the display list, scale, geometry
or work area may have changed. Schedule a fresh snapshot on the host loop.
A single wake may cover multiple changes. Do not block in the callback.
Keep callback code alive until replacement or synchronous detach with NULL,
and through any already executing call. Detach before unloading the host.
Native implementations remove their observers on detach. Without a handler
there is no display polling. The wrapper ABI uses the same signature under
`setDisplayChangeHandler` and provides `void freeDisplayJSON(const char *)`.

Each rectangle is four consecutive doubles in x, y, width, height order.
A display record is its full bounds followed by two doubles, scale factor
and primary flag (0 or 1). Use finite values and positive width, height and
scale. Use naturally aligned caller-owned buffers. Conversions support the
same input and output rectangle. No function retains these pointers.

- Use global logical coordinates with x increasing right and y down.
  On macOS the wrapper converts Cocoa points to a top-left origin using the
  primary screen height. Windows uses the monitor layout in logical pixels
  anchored at the primary screen. Linux uses the GDK virtual desktop layout
  and its reported scale. The compositor may limit global positions or expose
  only integer backing scales. Negative positions are valid.
- `electrobunBestDisplay` returns the zero-based index with the largest area
  of overlap. Outside the desktop, it chooses the shortest edge or corner
  distance. Ties favor primary, then input order. Invalid records are skipped.
  An empty list returns `unavailable`. A list with no valid records returns
  `invalid_argument`. Use the selected work area to position window controls.
  Indices and OS IDs may change when a monitor disconnects.
- Physical coordinates are backing pixels relative to that display's top-left.
  Subtract its global logical origin before multiplying by its own scale.
  The inverse divides by that scale and adds the logical origin. Fractions
  and overhangs survive both conversions. Split a spanning rectangle before
  rasterizing separately on each display. The snapshot lacks an absolute
  physical desktop origin, so these conversions cannot infer one.

## Tray controls and placement

```c
uint32_t electrobunSetTrayTooltip(uint32_t id, const char *text);
uint32_t electrobunSetTrayClickHandler(uint32_t id, void (*handler)(uint32_t id, const char *json));
uint32_t electrobunSetTrayMenuTrigger(uint32_t id, uint32_t trigger);
uint32_t electrobunUpdateTrayMenu(uint32_t id, const char *menuJson);
uint32_t electrobunPopupTrayMenu(uint32_t id, uint32_t position, double x, double y);
uint32_t electrobunGetTrayBounds(uint32_t id, double out4[4]);
uint32_t electrobunGetTrayPopupBounds(uint32_t id, double width, double height, double gap, double out4[4]);
```

Use the existing tray ID and serialize calls on the owning host thread. Each
operation returns a Core status. Support varies by desktop and wrapper version.
Treat unavailable as a missing capability. An unknown or removed tray returns
invalid_handle. Core caches successful settings on hide and reapplies them on
show. Setting a hidden tray stages its value if the wrapper exports the setter.
If a native setter rejects it on show, the tray stays hidden. A failed update
leaves the previous setting intact. Removal frees cached strings.

- Tooltip input is NUL-terminated UTF-8 up to 4096 bytes. Windows allows at
  most 127 UTF-16 code units. An empty string clears the tooltip.
- The optional click handler receives borrowed UTF-8 JSON such as
  `{"button":2,"modifiers":5}`. Buttons are 0 unknown, 1 left, 2 right and
  3 middle. Modifier bits are 1 Shift, 2 Control, 4 Alt/Option and 8 Meta/Command.
  This supplements the existing tray action callback. Pass NULL to detach.
  Keep the handler alive through delivery of any already queued callbacks.
- Triggers are 0 platform default, 1 left, 2 right, 3 either and 4 manual.
  Popup position 0 anchors to the tray, 1 uses the cursor and 2 uses explicit
  global logical x and y, which may be negative. A hidden tray or missing menu
  returns unavailable. A successful call can queue the popup. It does not imply
  the user selected an item.
- Update takes a complete UTF-8 JSON menu array in the existing `setTrayMenu`
  format, up to 1 MiB. Pass `[]` to clear. When a native menu is tracking,
  the wrapper may defer application until close or return would_block.
- Both bounds calls write x, y, width and height as four consecutive doubles
  only on success. Coordinates match top-left logical display snapshots.
  Missing or hidden icons return unavailable. Popup bounds use the display
  with the largest overlap, position the window inward from the nearest
  work-area edge, then clamp position and size to that work area. Supply finite
  positive dimensions and a finite nonnegative gap. No strings change ownership.
  The legacy `getTrayBounds` keeps its original coordinates and ownership.

Native wrappers export the same names with a tray pointer replacing the ID
except for popup bounds, which Core computes. Wrappers consume setter inputs
synchronously, route detailed clicks through the existing menu dispatcher
with the numeric ID, and avoid synchronous callbacks while replacing settings.

## Legacy error text and clipboard ownership

Read and copy `electrobun_core_last_error()` on the OS thread that made the
operation, before another Core call on that thread. Hosts with migrating tasks
must pin the operation and error retrieval together. The borrowed text is
thread-local, with an explicit fallback message for errors over 2,047 bytes.
Do not free it. New status-returning operations report their outcome directly.

Release each non-null `clipboardReadImage` result exactly once with
`clipboardFreeImage` from the same Core instance. Do not use the host allocator.
For bounded caller-owned reads, use `clipboardCopyPNG` instead.

## Launch events

```c
uint32_t electrobunSetLaunchWakeHandler(void (*handler)(void));
uint32_t electrobunReadLaunchEvent(uint8_t *bytes, uint32_t capacity, uint32_t *out_length);
```

The trusted main process registers one wake callback. The callback can run
synchronously during registration or on a producer thread. Only schedule a
drain on the application loop in the callback. Do not wait on that loop or
stop the launcher from the callback. Keep it alive until unregistered with
NULL. Detaching from inside a callback does not cancel that in-flight call.

Each wake covers the entire queue. Read until `would_block` (empty), including
events that arrived during the drain. Each successful read removes one event
and copies exactly `*out_length` UTF-8 JSON bytes without a terminator. The
caller owns the output. NULL with zero capacity probes the length. A short
buffer returns `buffer_too_small` and the required size without consuming the
event. Use a single reader. Ignore unknown future fields.

- `{"kind":"url","url":"example://path"}` preserves the original encoded URL.
- `{"kind":"file","url":"file:///tmp/example%20file"}` identifies file URLs.
- `{"kind":"second-instance","argv":["--","file"],"cwd":"/tmp"}` carries the
  application arguments and original working directory.

While a wake handler is installed, the queue consumes URL and file opens
instead of the legacy callback. On detach any unclaimed URLs become available
to the legacy callback again. Separate identical opens remain separate events.
Late SDKs should register before reading so AppKit can transfer pending opens.
The queue is process-local, volatile, and cleared on shutdown. Never log
launch payloads or forward them to untrusted web content.

The queue accepts up to 128 entries and 2 MiB of payload storage, including
legacy URL copies. Each event accepts up to 256 KiB of input text, 4,096
arguments and 1 MiB of JSON. Reject malformed UTF-8 and embedded NULs. Failed
admission leaves previous entries intact. Forwarding code must acknowledge
only accepted events and handle backpressure. AppKit has no retry channel.

On macOS the pre-registration AppKit backlog has its own 128 URL, 2 MiB
limit with up to 256 KiB per URL. Overflow cannot evict earlier pending opens.
Release CI verifies cold and warm delivery on both Mac architectures.
To repeat the check on an interactive Mac, run
`bash package/scripts/test-macos-launch-events.sh <devkit>` from the repo root
with a staged launcher, Core, native wrapper and libasar. The smoke app is
ad hoc signed, targeted explicitly and never registers a default handler.

### Opt-in instance ownership

Call `electrobunClaimInstance(const uint8_t *json, uint32_t len, uint32_t *primary)`
once at startup, before creating a window. Install the launch wake handler
first to transfer pending OS opens. The request is UTF-8 JSON, for example
`{"identifier":"org.example.app","channel":"stable","profile":"work","argv":["--","doc"]}`.
Use the actual application arguments, excluding the executable. Pass an
optional absolute `cwd` or let Core use the launcher's original directory
(ELECTROBUN_LAUNCH_CWD), falling back to the process directory.
Profile defaults to the empty string. Use a consistent identifier, channel
and profile across launches. Apps that skip this call remain multi-instance.

Only inspect the role on success. A primary (1) owns the listener until
`electrobunReleaseInstance()` or shutdown. A secondary (0) has received
acknowledgement of queue admission and should exit without making windows.
The primary chooses which window to focus when draining events. An error is
never permission to assume ownership. Treat forwarded arguments and cwd as
untrusted, even for local users. An acknowledgement does not imply that
the application has opened a file or processed the event. Automatic retries
of a single transport request use a bounded deduplication cache. A new
claim is a new request.

The wake callback can run on the listener thread. Schedule work on the app
thread and return promptly. Claim and release return would_block from a
forwarding callback. Release is idempotent and may wait for the listener.

On Windows and Linux, the installers pass `--electrobun-open --` followed
by OS association targets. Preserve this prefix when claiming an instance.
For a participating app the primary queues each open exactly once in argument
order, including its initial targets. A batch either fits or fails as a unit.
An empty desktop shortcut launch does not enqueue an open. Existing URL
escapes are preserved, and absolute file paths become escaped file URLs.
Plain arguments including an ordinary `--` remain second-instance events.
The marker is a routing convention, never proof of origin or authorization.
Multi-instance apps continue to receive the raw launch arguments.

### Launch at login

Use electrobunGetLoginItem(uint32_t *state) to query and
electrobunSetLoginItem(bool enabled, uint32_t *state) after a user choice.
Both return the standard status. The output values are 0 disabled, 1 enabled,
2 awaiting approval, and 3 not found. Inspect the status first. A denied
enable can return state 2. Refresh after the user changes OS settings.
Missing wrapper symbols or unsupported installations report unavailable.
No background observer is installed.

The macOS implementation uses the current app's SMAppService. Windows
targets the installed per-user launcher and respects Startup Apps settings.
Linux manages only the app's own XDG autostart entry. Uninstall leaves
externally edited entries untouched. OS or enterprise policy may still
prevent an enabled app from starting.

## Operation notifications

`electrobunSaveAsWithWake` and `electrobunDragFilesWithWake` use the same ABI as
their respective operations below except that the wake argument has type
`void (*wake)(void)`. Hosts that use these entry points check their outstanding
tokens for completion on wake and after registration, since completion can be
inline. Each operation retains its own callback. Read and release rules are unchanged.
## Bundled WebView resource streams

```c
uint32_t electrobunInstallWebviewResources(uint32_t viewId,
    const char *origin, void (*wake)(uint32_t));
uint32_t electrobunReadWebviewResourceEvent(uint32_t viewId,
    uint8_t *dst, uint32_t capacity, uint32_t *length);
uint32_t electrobunBeginWebviewResourceResponse(uint32_t viewId,
    uint64_t requestId, uint32_t status, const char *mime, uint64_t total,
    uint64_t *offset, uint64_t *length);
uint32_t electrobunWriteWebviewResource(uint32_t viewId,
    uint64_t requestId, const uint8_t *bytes, uint32_t length);
uint32_t electrobunCancelWebviewResource(uint32_t viewId, uint64_t requestId);
```

Use this trusted-host API to supply resources to one bundled CEF document.
It has no effect on OS URL associations or deep links. Create an empty
sandboxed CEF view with bundled resources enabled and no custom preload.
Before any load, install one exact lowercase origin such as `views://app`
without a port, path or trailing slash. The host `internal` is reserved.
If installation fails, remove the view. Other renderers or older wrappers
without native initiator verification return unavailable. Do not fall back
to a privileged bridge. This registration is exclusive with a WebView
policy or independent navigation guard.

Load the trusted local document. Wait until load completes before requesting
resources. The renderer can deny early requests before native commit. Only
GET subresources from that verified main frame, browser and origin may use
the reserved prefix, for example `views://app/__electrobun_resource/media/42`.
Child frames, downloads, navigations and opaque initiators are denied.
Responses are visible to scripts running in the trusted document. Never load
untrusted scripts into it. A subsequent main-document navigation, including
a reload, permanently revokes access. Create a new view to resume. Renderer
loss and removal invalidate outstanding work.

The required wake receives a view ID on a producer thread. Schedule a drain
on the host loop. Keep the callback alive until view removal. Read until
would_block or closed into a reusable 32,768-byte buffer. Each ok result
contains one UTF-8 JSON object with no trailing NUL. A size probe or short
buffer returns buffer_too_small with the required size without consuming.

```json
{"kind":"request","requestId":7,"path":"media/42","range":"bytes=2-5"}
```

A path is a percent-decoded resource key relative to the prefix. Reject
dot segments, empty components, encoded separators, queries and fragments.
The encoded path is limited to 4096 bytes. Map keys to an explicit set
of application assets. Never interpret a request as filesystem authority.
The range is empty or a single bytes range of at most 64 ASCII bytes.

Begin exactly once with status 200 or 400–599 except 416. Supply an ASCII
MIME type/subtype of up to 127 bytes without parameters and the full byte
length up to 2^53−1. Core handles bounded, open-ended and suffix ranges
on successful responses, including 206 and 416. Send exactly the returned
length starting at the returned offset. Zero needs no writes.

Each successful write copies its entire 1–65,536 byte chunk. A would_block
result accepts nothing. Retain the chunk and retry after a writable event.
A cancelled event tells the producer to abandon incomplete work. Both events
contain only kind and requestId. Cancel explicitly on producer failure.
Core holds at most 256 KiB of unread body bytes per stream, with limits of
8 streams per view and 32 total. Consumer cancellation, EOF and view teardown
release buffers. Never expose these host calls or application paths to guests.

## WebView print dialogs, PDF and snapshots

```c
uint32_t electrobunWebviewOutputCapabilities(uint32_t viewId, uint32_t *flags);
uint32_t electrobunStartWebviewOutput(uint32_t viewId, uint32_t kind,
    const char *path, const char *optionsJSON, void (*wake)(uint64_t), uint64_t *token);
uint32_t electrobunStartWebviewOutputWithWake(uint32_t viewId, uint32_t kind,
    const char *path, const char *optionsJSON, void (*wake)(void), uint64_t *token);
uint32_t electrobunGetWebviewOutputDocument(uint32_t viewId, uint64_t *document);
uint32_t electrobunStartWebviewOutputForDocument(uint32_t viewId, uint64_t document,
    uint32_t kind, const char *path, const char *optionsJSON,
    void (*wake)(uint64_t), uint64_t *token);
uint32_t electrobunStartWebviewOutputForDocumentWithWake(uint32_t viewId, uint64_t document,
    uint32_t kind, const char *path, const char *optionsJSON,
    void (*wake)(void), uint64_t *token);
uint32_t electrobunReadWebviewOutput(uint32_t viewId, uint64_t token);
uint32_t electrobunCancelWebviewOutput(uint32_t viewId, uint64_t token);
uint32_t electrobunReleaseWebviewOutput(uint32_t viewId, uint64_t token);
```

Only the trusted host may supply paths, operation tokens and view IDs. Query
the actual view and renderer before offering output. Use exactly one kind.

Before opening Save As or waiting for another asynchronous decision, capture
the view's current committed document with `electrobunGetWebviewOutputDocument`.
Keep the opaque nonzero 64-bit value in the trusted host without losing precision.
It requires no release. Capture returns `would_block` while the document is
unstable. Use the corresponding `ForDocument` start after the prompt. The
native UI thread compares the ticket immediately before starting output.
Navigation (including a reload of the same URL), renderer loss or view removal
invalidates the ticket. A stale ticket returns `cancelled` on a live view,
with zero token and no wake. A removed view returns `invalid_handle`.
A zero ticket is invalid. When these optional exports or native support are
missing, report `unavailable` and never retry with an unguarded start.
Immediate output calls continue to target the current document.

| Capability bit | Meaning |
| --- | --- |
| 1 | Print dialog with explicit user interaction |
| 2 | PDF export |
| 4 | PNG capture of the WebView viewport independent of screen occlusion |
| 8 | Print dialog page settings |
| 16 | PDF page settings |
| 32 | Launch-only print dialog. Success indicates the platform accepted opening its UI. Job submission and completion are unknown. |

Windowed CEF on macOS, Windows and Linux offers PDF export with optional
page settings and viewport PNG (bits 2, 16 and 4). It supports one pending
output per view across both formats. PDF export uses the document’s print
layout. Explicit dimensions take precedence over CSS page size. The
primary browser child must be shown and attached to its window for the
capability query, document ticket and start. Covering that window with
another does not affect capture. Hiding it temporarily prevents output.
Showing the same committed page again preserves its ticket. Windowless
CEF and popups do not offer these operations.

Use a null or empty path for print. No API silently selects a printer.
Export requires a new absolute UTF-8 path (up to 128 KiB, subject to OS
limits), an existing parent directory and a .pdf or .png extension as
appropriate. Core retains the directory handle and leaf name. Native code
receives no path. Core checks the PDF envelope (up to 64 MiB) or PNG
structure (same limits as clipboard), stages the data and links it without
replacing any existing file. A conflicting destination returns denied.
No browser-script, screen-capture or print-to-default-printer fallback is
attempted. The renderer must bind output to the original document.

Use null, an empty string or {} for renderer defaults. When supported for
print or PDF, the following complete JSON object specifies page dimensions
and margins in points (72 per inch). Swap width and height for landscape.
Both dimensions must be 36–14400, margins nonnegative with at least one
point of printable content per axis. Numbers must be finite. Options accept
up to 2048 UTF-8 bytes. Snapshots accept defaults only.

```json
{"width":612,"height":792,"marginTop":36,"marginRight":36,"marginBottom":36,"marginLeft":36}
```

Start accepts up to 16 outstanding jobs across the process, one per view.
On ok, keep the returned 64-bit token intact. The optional wake runs on a
producer thread and can arrive before start returns. Queue a status check
and return promptly. Runtimes unable to marshal a 64-bit callback argument
should use WithWake and inspect their pending jobs. Check once after start.
Read returns would_block while pending, otherwise the terminal status
without consuming it. Release terminal results before reusing the view.
Keep callback code alive through release or removal.

Cancel is idempotent until release. An accepted cancellation makes status
terminal immediately. It cannot retract an already accepted dialog, submitted
job or published file. Navigation and renderer loss cancel pending work.
Removal and shutdown drop pending jobs without waking a destroyed owner.
Late completions cannot publish a cancelled or released result.

## Native Save As

```c
uint32_t electrobunSaveAs(uint32_t window_id, const char *folder,
    const char *filename, const char *extensions,
    void (*wake)(uint64_t token), uint64_t *out_token);
uint32_t electrobunReadSaveAs(uint32_t window_id, uint64_t token,
    uint8_t *bytes, uint32_t capacity, uint32_t *out_length);
uint32_t electrobunCancelSaveAs(uint32_t window_id, uint64_t token);
uint32_t electrobunReleaseSaveAs(uint32_t window_id, uint64_t token);
```

Start presents an asynchronous, window-owned native save dialog. The OS
handles overwrite confirmation. The dialog selects a destination only.
Writing the file and handling changes to it remain the caller's responsibility.
Hosts exposing paths to untrusted guests should restrict writes to the chosen
target and revalidate its identity before replacing data. A filter grants no
authority to write.

Use a live window ID. Pass borrowed NUL-terminated UTF-8 strings or NULL
or empty strings for defaults. Reject embedded NULs before conversion.
The optional absolute starting folder may use up to 128 KiB. The suggested
filename is one component up to 255 bytes, excluding slash, backslash,
colon, ASCII controls, `.` and `..`. Supply up to 32 comma-separated
extension hints such as `txt,md,tar.gz`. Each uses up to 63 bytes of ASCII
letters, digits, plus, hyphen, underscore and dots between nonempty parts.
Platforms may apply additional file naming and filtering rules.

A successful start writes a nonzero 64-bit token. A rejected start zeros the
token and sends no wake. Each live window can hold one request including its
unreleased result. The process limit is 32. Exhaustion returns `would_block`.
A missing native capability returns `unavailable`.

The optional wake is a process-lifetime dispatcher. It can run on any thread,
including inline after token publication and before start returns. Queue the
token on the owning event loop and check ownership again before delivery.
Pass NULL to poll. Read returns `would_block` until completion, then a
repeatable terminal status. On success, probe with NULL and zero capacity
for `buffer_too_small` and the exact byte count. Copy the absolute UTF-8
path into that many bytes without a trailing NUL. Maximum size is 128 KiB.
Only a successful read supplies a path.

Cancel makes a pending request terminal synchronously and requests native
dismissal. The first terminal outcome wins and later cancellations are harmless.
Release returns `would_block` while pending. To abandon, cancel then release.
Window destruction or Core shutdown invalidates outstanding tokens, frees
results and requests dismissal without waiting for the UI. Handle teardown
independently of wake delivery. An already dispatched wake may refer to a
stale token, and an invalidated token returns `invalid_handle`.

## Native file drags on WGPU views

```c
uint32_t electrobunSetFileDrop(uint32_t view_id, uint32_t actions,
    void (*wake)(uint32_t view_id));
uint32_t electrobunReadFileDrop(uint32_t view_id, uint8_t *bytes,
    uint32_t capacity, uint32_t *out_length, double *out_x, double *out_y,
    uint32_t *out_action);
uint32_t electrobunDragFiles(uint32_t view_id, const char *const *paths,
    uint32_t count, uint32_t actions, void (*wake)(uint64_t token),
    uint64_t *out_token);
// Trusted WebView source, same read/release operations and path limits.
// Requires an active native primary press owned by the named WebView.
uint32_t electrobunDragWebviewFilesWithWake(uint32_t webview_id,
    const char *const *paths, uint32_t count, uint32_t actions,
    void (*wake)(void), uint64_t *token);
uint32_t electrobunReadDragFiles(uint32_t view_id, uint64_t token,
    uint32_t *out_action);
uint32_t electrobunReleaseDragFiles(uint32_t view_id, uint64_t token);
```

Use the receiving or originating Core WGPU view ID. The action mask allows
copy (1), link (2), or both (3). The negotiated result is a single action.
An incoming offer matching both prefers copy. Move and deletion are excluded.
These optional symbols leave existing WebView drag handling unchanged.

Drop registration applies to the whole view and takes precedence over legacy
GPU UI file drops while installed. Detach with zero actions and NULL wake.
Successful replacement, detach and view destruction discard the old queue.
A failed replacement keeps the previous registration. A native drop adds
one entry per accepted file. Each entry carries the absolute UTF-8 path,
action and view-local logical coordinates measured from the top left.
The FIFO rejects excess files at 64 unread entries or 1 MiB of path bytes.
A wake signals a transition from empty to nonempty. Use one consumer per
view and drain until `would_block`. Supply all output pointers even for a
NULL, zero-capacity probe. A short buffer returns `buffer_too_small` and
the required byte count, preserving the entry. Only `ok` consumes it. The
returned path omits a NUL terminator.

Start an outbound drag during an active primary pointer gesture on the
source view. Pass 1–64 borrowed absolute NUL-terminated UTF-8 paths with up
to 1 MiB combined, excluding terminators. Each path in either direction is
limited to 128 KiB. Bindings must reject embedded NULs. A rejected start
returns zero in the token output and emits no wake. An accepted start
publishes a nonzero 64-bit token. Only one outgoing request may be tracked
per view. Read returns `would_block` until completion, then a repeatable
terminal result. Only `ok` returns a nonzero action. Release after completion
including cancellation. Releasing earlier abandons observation of the
operation. Data already handed to the OS cannot be recalled.

Both optional wakes are permanent, thread-safe dispatchers. Use NULL to poll.
A wake may arrive inline or from another thread. Queue the ID or token only,
then revalidate ownership on the receiving event loop. Hold no UI locks
across registration or start. View destruction invalidates registrations
and tokens without a terminal wake. Already queued wakes may be stale.
Destroy views and finish native event-loop shutdown before unloading Core.

The trusted host must restrict guest reads to the exact files dropped on
that receiving view for the current registration lifetime. Revoke grants
on replacement, detach or teardown. Validate outgoing guest access before
passing paths to the OS. Core supplies paths to trusted hosts and does not
authorize a guest to read siblings or export arbitrary files.

## App secrets

Trusted desktop hosts can call the synchronous C ABI below on a worker after
native wrapper initialization. It is unavailable to guests and renderers.
Do not expose a generic proxy to untrusted code.

```c
uint32_t electrobunSecret(uint32_t op, const uint8_t *key, uint32_t key_len,
                          uint8_t *data, uint32_t data_len, uint32_t *used);
```

Keys are 1–256 UTF-8 bytes excluding NUL. All buffers must be disjoint and
valid for the call. `used` is required and receives zero except on a successful
read. Callers own all buffers and should wipe them after use.

| op | data |
| --- | --- |
| 1 get | Exactly 2048 writable bytes. Only the first `*used` bytes contain the value. The remaining bytes are zero, including the whole buffer on failure. |
| 2 set | 1–2048 borrowed binary bytes. Core leaves the input untouched. |
| 3 delete | NULL and length zero. |

This API has its own result codes. 0 means success, 1 unavailable, 2 denied,
3 cancelled, 4 failed, 5 invalid argument, 8 would block, 10 missing item
and 11 locked. No detailed error is returned via Core's last error.
Handle missing OS support or an inaccessible store without plaintext fallback.

Core verifies a stable or canary installation by matching package metadata
and the installer record to the running executable's location. Unpackaged
or unverifiable installations return unavailable. The service name is
`Electrobun.v1.` plus lowercase SHA-256 hex of the identifier, a NUL byte
and the channel. The account is lowercase SHA-256 hex of the key bytes.
This keeps namespaces stable across updates. The hashes provide logical
separation only. Access control depends on the OS store and its entitlements.
