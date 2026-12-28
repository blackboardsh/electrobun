# Named sidecars from Odin

Launch a helper by its declared manifest name from a trusted main-process worker.
Core enforces the packaged launch policy for arguments and environment variables.
Each launch yields a unique opaque handle. Keep Core loaded until the worker has
released it. Copies of a handle refer to the same child.

```odin
id, status := eb.startSidecar(core, {name = "reader", args = []string{"file with spaces"}})
if status != .Ok { return status }
defer eb.sidecarRelease(core, id)
// Write input, close stdin, drain both output streams and collect the exit.
```

`SidecarOptions` also accepts `env: map[string]string`. Inputs must be UTF-8
without embedded NULs, with at most 1024 arguments, 256 environment entries and
64 KiB of JSON after escaping. The SDK borrows those values during launch.
`hasSidecarBindings` checks Core exports only. A launch may still return
`.Unavailable` for a missing runtime or manifest and `.Denied` for a policy
violation. Start errors are separate from exit codes.

## I/O and lifetime

- `sidecarRead(core, id, .Stdout, dst)` and `sidecarWrite(core, id, bytes)`
  return a byte count and a `CoreStatus`. Buffers must be nonempty and remain
  caller-owned. Process only the transferred prefix. Keep the unwritten suffix.
- On `.WouldBlock`, call `sidecarReady(core, id, stream)` on a worker and
  retry after `.Ok`. It sleeps until the stream is ready or ends. Use
  `.Stdin` for writes and `.Stdout` or `.Stderr` for reads.
- Use independent workers for the input and both output streams when handling
  large transfers. A child can stall on a full stdout or stderr pipe while
  waiting for more input. Close stdin with `sidecarCloseInput` after writing.
  Read each output through `.Closed`, even after the child exits.
- `sidecarWait(core, id, timeout_ms)` returns a `SidecarExit` and a status.
  Only inspect the exit kind and code on `.Ok`. Zero timeout returns immediately.
  A timeout reports `.WouldBlock`. Positive timeouts, launch, readiness waits and
  release belong on workers.
- `sidecarCancel` terminates the child and discards remaining output.
  Still call `sidecarRelease` once. Release stops a running helper and joins
  workers. Core owns the application shutdown path.

## Running the binary fixture

Run `odin test .` from this SDK directory for the standalone ABI tests. To test
the real supervisor, stage a disposable bundle with the configured Core,
native libraries and sidecar runtime next to the executable. Compile
`../../core/sidecar_fixture.zig` for the target and stage it as
`Resources/sidecars/reader/tool` with executable permissions. Place
`Resources` next to the executable directory. Put this manifest in
`Resources/sidecars/sidecars.json` for macOS ARM64.

```json
{
  "schemaVersion": 1,
  "target": "macos-arm64",
  "sidecars": {
    "reader": {
      "runtime": "binary",
      "executable": "reader/tool",
      "launch": { "allowArgs": true, "env": ["READER_MODE"] }
    }
  }
}
```

Use the matching target and executable filename on other platforms.
Build and run the host from the SDK directory with the bundle path in `BUNDLE`.

```sh
odin build sidecar_smoke -out:"$BUNDLE/MacOS/odin-sidecar-smoke"
"$BUNDLE/MacOS/odin-sidecar-smoke"
```

The smoke host uses a worker and tests actual launch, permissions, separate
handles, cancellation, Unicode input, binary I/O, exit status and release.
