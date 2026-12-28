# Optional desktop sidecar ABI

Use the trusted main process to start a helper declared in the app bundle.
Core forwards these C calls to the optional `libElectrobunSidecars` library.
When loading it, use the platform suffix and keep it loaded for the life of
the process. The first launch initializes one supervisor. Handle values belong
to the process. Guest bindings must check ownership before forwarding calls
and keep this surface inaccessible to remote pages.

```c
#include <stdint.h>

uint32_t electrobunSidecarStart(const uint8_t *json, uint32_t len, uint64_t *id);
uint32_t electrobunSidecarRead(uint64_t id, uint32_t output, uint8_t *dst,
                               uint32_t len, uint32_t *used);
uint32_t electrobunSidecarWrite(uint64_t id, const uint8_t *data,
                                uint32_t len, uint32_t *used);
uint32_t electrobunSidecarReady(uint64_t id, uint32_t stream);
uint32_t electrobunSidecarCloseInput(uint64_t id);
uint32_t electrobunSidecarWait(uint64_t id, uint32_t timeout_ms,
                               uint32_t *kind, uint32_t *code);
uint32_t electrobunSidecarCancel(uint64_t id);
uint32_t electrobunSidecarRelease(uint64_t id);
uint32_t electrobunSidecarShutdown(uint32_t grace_ms);
```

Every return value is a [Core status](API.md). Preserve all 64 bits of each
nonzero handle. All pointers are required, borrowed for the duration of the
call, and must point to separate valid storage. Lengths count bytes and
exclude any terminating NUL. Inspect outputs only on success.

## Launch policy

Pass a UTF-8 JSON object of at most 65,536 bytes. The name is required. Both
args and env default to empty. Only strings are accepted as arguments and
environment values. The maximum counts are 1,024 arguments and 256 variables.
Duplicate object fields, embedded NULs and unknown fields are invalid.

```json
{"name":"reader","args":["a document.txt"],"env":{"READER_MODE":"fast"}}
```

The process executable determines the location of
`../Resources/sidecars/sidecars.json`. The bundle supplies the executable,
working directory, allowed environment names and argument policy. The helper
gets the requested environment without inheriting the app's secrets.
For Cottontail on Windows the supervisor also supplies `SystemRoot` from
`GetSystemWindowsDirectoryW` unless the caller supplies a permitted value.
There is no shell expansion. Unknown helpers or forbidden options return denied,
missing files or incompatible manifests return unavailable, and the 16-child
limit returns would_block. Release a handle to free a slot. Start failures
are separate from a successful launch followed by a nonzero exit.

## Worker and I/O rules

- Run Start, Ready, Wait, Release and Shutdown on workers. Read and Write
  never wait for pipe data or space. Each copies a positive prefix of the
  caller buffer, up to the available space or bytes in a 64 KiB channel.
  A zero-length request is invalid. Retry only the remaining suffix.
- Ready waits for one stream. Stream 0 is writable stdin, 1 readable stdout
  and 2 readable stderr. Only 1 and 2 are valid for Read. A successful wake
  is a hint, so handle would_block if a concurrent caller got there first.
  Cancellation, stream closure and release wake blocked workers.
- Drain stdout and stderr independently while feeding stdin and waiting.
  Blocking on one full channel can prevent progress on the others. CloseInput
  sends EOF after buffered writes. Wait with timeout 0 checks immediately.
  A timeout returns would_block. On success, kind 1 means exit code, 2 signal,
  3 stopped and 4 unknown. The code contains the corresponding value.
  Read each output through closed after exit to collect trailing bytes.
- Cancel requests forced termination. Release exactly once per successful
  launch. It removes the handle and joins cleanup, terminating any surviving
  helper. Treat outstanding operations as interrupted on teardown. A stale
  handle returns invalid_handle.
- Call Shutdown only on approved exit or update. It closes admission, sends
  EOF, allows a shared grace interval capped at 5,000 ms and cleans up
  survivors. Joining workers is additional to the grace period. Shutdown
  is idempotent and permanently closes this process's supervisor. A vetoed
  quit must leave it running.

## Optional POSIX crash ownership

Matched POSIX kits advertise the integer `sidecarOwnerVersion` as `1`
in `native-devkit.json`. A compatible Hutch packager copies this field to
`Resources/build.json` only when the app declares helpers and the result
fits the launcher's existing 10 KiB metadata limit. Older kits, older
packagers, standalone Spark devkits and apps without helpers omit the field.
Without it the launcher starts no additional thread and supervision stays
in process. Windows retains its Job Object. For paired
bundles only, launching the runtime directly or through an old launcher
cannot start helpers. The runtime never invokes a launcher on its own.

Each paired generation loads the signed adjacent supervisor in the existing
launcher, creates one private socketpair, passes a generation ticket and
one endpoint to the runtime, and starts one blocking event thread. There is
no listening socket, public role, background polling or signal policy change.
An allowed request starts a helper after both parties check the declaration
and the launcher verifies the library, metadata and sidecar manifest are
still from the same installation. The signed installation must be immutable
during a request. The launcher retains ownership of every helper PID. The
runtime holds the original stdio pipes and a private control socket per
helper. Only the first request needs to claim the inherited endpoint.

The launcher waits for the exact app PID. When the runtime dies the launcher
interrupts the endpoint, joins helper cleanup and only then accepts the next
relaunch generation. This works even if a fork-only descendant still holds
the host endpoint. The runtime sets close-on-exec on first supervisor
initialization. Earlier subprocesses can inherit the endpoint, so each
request socket must also match the runtime PID and UID. Inherited descriptors
can still interfere with availability. The launcher refuses automatic
child reaping (SIGCHLD ignored or SA_NOCLDWAIT). Cleanup requires the launcher
to survive the runtime. It excludes simultaneous group kills such as
a second Ctrl+C or expiry of the existing ten-second SIGINT shutdown timer,
and helpers that deliberately leave their groups.

macOS uses kqueue process events. Linux uses `pidfd_open` where available.
When seccomp is active or cannot be ruled out, the launcher avoids probing
that syscall because a filter could terminate it. In this case, or on older
kernels and headers, each active helper uses one blocking `waitid(WNOWAIT)`
observer with a 1 MiB stack (including static TLS on glibc) and one eventfd
(at most 16 observers). The launcher joins the observer after signalling
the group and before reaping
the leader. Resource exhaustion fails that start independently. The sandbox
must permit spawning, waiting, signalling, threading and eventfd creation.

Run `python3 test-sidecar-owner.py /path/to/launcher /path/to/libElectrobunSidecars.dylib`
from this directory with matching binaries (use the `.so` on Linux).
The fixture builds disposable C hosts and copies the supplied binaries into
private bundles. It covers legacy and standalone launch, mismatched metadata,
closed standard streams, descriptor pressure, host crash, cancellation,
fork-only inheritance and the real launcher's restart barrier. Linux runs
the transport fixture with automatic selection and again with the blocking
observer forced, including natural exit and cancellation of concurrent helpers.
