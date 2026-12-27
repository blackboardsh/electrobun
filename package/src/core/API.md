# Additive desktop Core ABI

Existing entry points keep their current ownership and error conventions. SDKs
supporting older Core libraries must resolve new symbols optionally and report
an unavailable capability if the symbol is missing. Privileged entry points are
for the trusted host. Never forward native pointers, process-wide registries or
arbitrary command names to web content.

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
To exercise cold and warm delivery on an interactive Mac, run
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
