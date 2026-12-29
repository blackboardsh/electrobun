# Packaged sidecar smoke

Run from the repository root with a freshly built or verified native devkit, Node 24,
the matching Hutch engine, pinned Bun and Zig 0.17.1. The devkit must contain the
Spark worker, sidecar supervisor, both Spark runners and the JavaScript and Zig SDKs.
Use the regular desktop test environment with a GUI session. Hutch needs its
usual toolchain cache or network access to resolve missing tools.

On macOS, install the Xcode command line tools and run in the desktop session.
Use the same Hutch version as the release build.

```sh
export HUTCH_NO_UPDATE_CHECK=1 HUTCH_RUNTIME=bun
export ZIG="$PWD/package/vendors/zig/zig"
engine="$(hutch self path "$EXPECTED_HUTCH_VERSION")"
node package/src/hop/native/test-sidecars.mjs package/dist "$engine"
```

On Linux, use the same environment with a native C compiler and the package's
GTK, WebKit, D-Bus and X11 test dependencies. On a headless runner use

```sh
dbus-run-session -- xvfb-run -a node package/src/hop/native/test-sidecars.mjs package/dist "$engine"
```

On Windows, use a native MSVC developer prompt for the runner's architecture.

```powershell
$env:HUTCH_NO_UPDATE_CHECK = '1'
$env:HUTCH_RUNTIME = 'bun'
$env:ZIG = (Resolve-Path package/vendors/zig/zig.exe).Path
$engine = (hutch self path $env:EXPECTED_HUTCH_VERSION).Trim()
node package/src/hop/native/test-sidecars.mjs package/dist $engine
```

The default command builds and launches two Spark apps, one in each optimization
mode. It checks the staged manifest, module format, native launcher and supervisor,
plus the strict app and nested Spark worker signatures on macOS. The guest
exercises denied launches, pipe backpressure, binary round trips, stderr
and stale handles. After a Bun worker reports its PID, the guest fills stdin
until a write would block, then cancels the worker with a read and an exit
wait pending. Both must finish before release. A native helper must survive
a quit veto and disappear on approved shutdown with pending operations.
Both helper PIDs must be gone when the launcher exits. Abrupt launcher
termination and installer upgrades need separate lifecycle tests.

The same command then builds a Bun app from the SDK's framed RPC fixture and a
Zig reader using the devkit's `zig-sdk/sidecar_rpc.zig`. It requires the fixture's
success message after a binary transfer, concurrent Unicode requests, stderr
drainage, error propagation, timeout, cancellation and a subsequent request.
For a separate Cottontail RPC run, use a Cottontail-enabled environment and append
`--cottontail` to the command. That run exercises only the Cottontail parent and
Zig reader.

For the artifact verifier alone, run
`node --test package/src/hop/native/test-sidecars.test.mjs`. It checks simulated
bundles for all three operating systems and never launches their contents.
