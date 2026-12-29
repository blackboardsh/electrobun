# Hello Spark on macOS ARM64

For Windows, Linux and cross-builds see [Thunder VM checks](VM.md).

This development bundle launches a Zig main process directly. It loads
Resources/main.wasm using zwasm, registers the Hop imports and binds guest
exports to the Electrobun GPU UI template. HTML and CSS are runtime resources.
Thunder presents GPU UI and the app’s own geometry on separate Metal surfaces.
When Metal is unavailable the host uses [software rendering](VM.md#software-rendering).
The WGSL UI shader is translated to Metal at build time. A sandboxed system WKWebView renders the HTTPS pane. No Bun,
compiler or browser engine is bundled.

Run from this directory with the Electrobun macOS ARM64 vendor dependencies,
Xcode command line tools, Git, Python 3, naga-cli 30.0.2 and the local Dash compiler on port 48175.

```sh
export VENDORS=/absolute/path/to/electrobun/package/vendors
export ZIG="$VENDORS/zig/zig"
export WORK="$(mktemp -d)"
node -e 'const fs=require("node:fs"); const src={}; for(const f of ["main.ts","cube.ts"]) src[f]=fs.readFileSync(process.argv[1]+"/"+f,"utf8"); process.stdout.write(JSON.stringify(src))' ../../sdks/hop/starter | \
  curl --fail --data-binary @- \
  http://127.0.0.1:48175/compile -o "$WORK/main.wasm"
./build.sh "$WORK/main.wasm"
"$WORK/Hello Spark.app/Contents/MacOS/hop" --smoke
open "$WORK/Hello Spark.app"
```

Use a dedicated WORK directory. The script stages source and builds there.
The smoke test
requires a graphical session. It simulates pointer input in the GPU UI tree,
checks reactive text, calls the tray handlers, verifies the checked menu
model and dark class, exercises cube drag and verifies that the two pane
rectangles change when the window resizes. WebKit network success is optional. It does not drive the macOS menu bar.

This prototype assumes the trusted starter contract, a single window and one
tray. Its resources and VM live for the life of the process. The initial template can
declare one static gpuview with id="scene" and one HTTPS webview. Both follow
the GPU UI layout watches. This Zig host calls Core directly and does not
provide the TypeScript BrowserView API. The first navigation has a 12 second
offline fallback. The direct build skips the launcher. Use the
Hutch steps below for the regular launch path. Both macOS dev paths apply
an ad hoc signature to the finished bundle and verify it with codesign.
This seals the resources but does not authenticate a developer. Gatekeeper can
still reject browser downloads without Developer ID signing and notarization.

## Stage a Hop devkit

With the package vendor Zig toolchain, Node, Python, Git and naga-cli installed, run
`npm ci --prefix ../../browser/hop` then `python3 build-target.py --stage-devkit /path/to/devkit`.
Use an existing target devkit containing the matching launcher, core and native wrapper.
The script adds the AssemblyScript compiler, the Spark AOT build tools and
four runners. Hutch chooses a single runner based on Thunder support and
`build.spark.optimize`. The default `releaseSmall` packages `main.wasm`.
`releaseFast` compiles a stripped native guest for the chosen OS and
architecture and omits the original guest WASM from the bundle.
For Windows builds naga-cli is unnecessary.

The compiler accepts AssemblyScript modules beside or below the entrypoint.
Hutch can also package precompiled Wasm. The root window supports reactive
text, input fields, one embedded browser and one optional scene. Child windows
use local `views://` resources. See the [SDK](../../sdks/hop/README.md).

## Package with the local Hutch build

Build Hutch in the hutch checkout using its patched Zig toolchain
with `zig build -Doptimize=ReleaseSmall`. After the host build above, run

```sh
export HUTCH_BIN=/absolute/path/to/hutch/zig-out/bin
./package.sh "$WORK/main.wasm"
```

The last line gives the app path. Run its `Contents/MacOS/launcher --smoke`
for the end-to-end check. The fixture uses a private copy of the cached
macOS ARM64 2.0.8-beta.17 devkit. It uses the Bun version selected by the
local Hutch engine for build helpers.
The script adds the new launcher, runner and native libraries only in that
copy. Each invocation creates a fresh project under WORK. Use a local APFS
volume for the clone operations. No release credentials are needed.

Hutch copies the compiled entrypoint and its three sibling resources into
Resources. The launcher selects hop from build.json, passes main.wasm and
forwards application arguments. The devkit provides the target executable.

## Programmable passes

Build with Thunder enabled. Clouds uses the same native Wasm for each
platform. The shader generator in the template emits Metal source for macOS,
packaged SPIR-V for Linux and packaged HLSL for Windows. Native input channel
10 exposes the selection to the SDK. The Vulkan and Direct3D packages carry
uniform offsets and texture bindings alongside the shader. Their loaders
are exclusive to native apps.

On macOS a transparent GPU UI layer sits above Metal. On Linux and Windows
the presenter composites the rasterized UI over a readback of the most recent
scene. Linux uses an offscreen Vulkan 1.1 device. Windows uses the system
D3D11On12 layer on the D3D12 queue, including WARP when available. The software renderer supports GPU UI and basic geometry
but cannot execute these programs.

On macOS set `SPARK_PROFILE_PASSES=1` when launching the native executable to log
`Thunder submission` timestamps in seconds. Compare consecutive
timestamps at a fixed drawable size. Keep the app visible and motion
enabled. Submission intervals measure pacing on the CPU. They do not measure
GPU execution time or guarantee display timing.

### Linux scene wake regression

After building the Linux devkit, run
`bash package/src/hop/native/fixture/scene/check.sh package/dist` from the
repository root. The check uses Zig, Mesa lavapipe, D-Bus, Xvfb, Xauth,
Openbox, xdotool, x11-utils and x11-xserver-utils. Local runs also use
naga-cli 30.0.2. Set `ZIG` or `NAGA` to an absolute tool path if needed.

Release CI translates the two Vulkan pipelines and this fixture once on
Linux x64 with `python3 spirv.py --stage <directory>` from this directory.
Linux runners use `ELECTROBUN_SPARK_SPIRV` to select that same run's shader
directory. They check each payload against its WGSL, generator and version
before use. A missing or mismatched input fails the build. The staged files
stay out of the SDK. Run `NAGA="$(command -v naga)" python3 -B test-spirv.py`
here to compare local and staged output byte for byte.

The fixture bundles one guest as both releaseSmall and releaseFast and
launches each on a private display. It checks silent startup frames, an idle
interval with no guest callbacks, explicit wake, key press and release,
loss of focus with a held key, and normal exit. The software Vulkan driver
covers scheduling and guest behavior without requiring a physical GPU.

## Spark launch delivery on macOS

On an interactive Mac, run `node test-launch.mjs <native-devkit>` from this
directory. It stages and ad hoc signs a releaseSmall Spark app, directs cold
and warm opens to it through LaunchServices, then starts a second copy with
application arguments from a different directory. The app delays subscription
until after startup and verifies both `onLaunch` and legacy `onOpenURL`
delivery. The test uses a unique app identifier and cleans up its temporary
bundle and private event files. It leaves default URL and file handlers alone.

## Desktop relaunch

Run `node test-relaunch.mjs <native-devkit>` in an interactive desktop session
on macOS, Windows or Linux. Add `--release-fast` for the native guest. A hidden
Spark app vetoes one request, approves a second, then checks that its replacement
can claim primary ownership. Each test uses a unique identity.

For a headless regression check from the package directory, set
`ELECTROBUN_TEST_LAUNCHER` to the freshly built launcher beside Core, then run
`node --test scripts/desktop-relaunch.test.mjs`. The fixture compiles with the
vendor Zig toolchain or `ZIG_BINARY`. It uses a small wrapper that fails with
exit 85 if Core waits for shutdown inside the event loop. The replacement
verifies exact arguments before exiting with 77.

## Headless Spark sidecars

A declared Spark helper runs in a separate process. The devkit stages
`spark-worker` alongside the desktop runners. The worker uses the pinned
zwasm interpreter without WASI. It does not initialize Core, create windows
or load the app's UI. An app only needs this executable when it ships Spark
helpers. The worker uses the same interpreter on every desktop target.

The [AssemblyScript example](fixture/sidecar/echo.ts) echoes binary stdin to stdout
and writes its optional first argument to stderr. To build and check a helper
against a native devkit from this directory, set `DEVKIT` to its root and run

```sh
node "$DEVKIT/hop-compiler.mjs" fixture/sidecar/echo.ts echo.wasm --worker
printf 'hello' | "$DEVKIT/spark-worker" echo.wasm "first argument"
node test-worker.mjs "$DEVKIT/spark-worker" "$DEVKIT/hop-compiler.mjs"
```

A precompiled module can use the same ABI. Export `run(): i32` and return an
exit status from 0 to 255. The host admits only the following imports and the
AssemblyScript `env.abort` trap. All parameters and results below are i32.
The runner bounds module size and linear memory to 16 MiB each, table size
to 65,536 entries and execution to the pinned interpreter's default fuel.

| Import | Behavior |
| --- | --- |
| `hop.readStdin(ptr, capacity)` | Read up to 65,536 bytes. Return the byte count, zero at EOF, or −1 on failure. |
| `hop.writeStdout(ptr, length)`, `hop.writeStderr(ptr, length)` | Write up to 65,536 bytes. Wait for downstream capacity. Return the byte count or −1 on failure. |
| `hop.argCount()` | Count arguments following the Wasm entrypoint. Excludes both executable and module paths. |
| `hop.readArg(index, ptr, capacity)` | Read an argument as UTF-8. Pass zero capacity for the byte length. Invalid indexes and undersized buffers return −1. |

Use the supervisor's cancellation API to stop a blocked worker. The worker
does not expose filesystem, network, environment or process creation APIs
to the guest. The parent controls which arguments reach each named helper.

## Motion preferences in Thunder scenes

Call `prefersReducedMotion()` from `electrobun/thunder` in the frame callback.
Spark reads the initial desktop preference and shares Core's appearance
observer with the app, including in scenes without an overlay. If only the
initial snapshot is available, the scene keeps that value. An unknown
preference defaults to full motion. An app can still offer its own Pause
control. The Tab Browser starter pauses its sunset on a reduced-motion change.

## Optional managed desktop updates

The host default is off. To opt in, set `build.spark.managedUpdateControls`
in the project configuration and package a managed Canary or Stable app
with direct update authority. Hutch 0.32.0-canary.13 writes
`managedUpdateControls: true`, `managed.appId` and `managed.apiUrl` into
`Resources/build.json`. The installed app must also have a version and
hash. Its managed ID, API URL, channel and direct authority must agree
with the local updater metadata in `Resources/version.json`. These checks
select the UI. Package authenticity remains the responsibility of the
packager, installer and Core updater.

Open **Updates…** from the following locations.

- On macOS use the application menu, above **Quit**.
- On Windows use the primary window's system menu via Alt+Space or a
  right-click on the title bar.
- On Linux focus the main Spark window and press F10. The matching GTK
  wrapper also handles F10 while an embedded WebKit page has focus. Older
  wrappers require focus on the Spark surface. Wayland uses XWayland.
- A tray-only app or a transparent app using the built-in `tray()` gets
  the action above **Quit** in its tray instead. Linux also keeps F10 for
  transparent windows because some desktops hide tray indicators. On Windows
  a managed borderless window with no tray gets a host tray with **Show Window**,
  **Updates…** and **Quit**. A guest-provided tray takes precedence.

The host leaves independent low-level tray handles and guest callbacks
alone. Guests importing `hop.updater` or `hop.onQuitRequested` own their
own flow. On macOS and Linux the same applies to `hop.setApplicationMenu`.
Close secondary windows through the app before approving a restart so
their close guards can run. Apps relying solely on child windows or a
custom low-level tray should supply their own update UI.

Copying the installation ID requires separate confirmation. Share it only
with the developer and clear the clipboard afterwards. **Check for Updates**
uses the current channel. Downloading and restarting each require a separate
choice. The menu command changes to a cancellation action while working.
A previously verified download can go directly to restart confirmation after
a fresh check. Declining keeps the current app running. The host uses Core's
existing installation and updater APIs and leaves Insights settings alone.

The fake Core tests in `managed_updates_test.zig` run in `test-linux.sh`.
The Linux popup test exercises the real menu parser in
`test-managed-updates-linux.sh`. The AppKit menu test runs in
`test-macos-presenters.sh`. Before shipping,
exercise installed upgrades, modal dialogs and cancellation on each supported
OS and architecture. Include closing the dialog, going offline, retrying
and verifying that the next installed build still offers the action.

On Linux, run `xvfb-run -a node package/scripts/test-linux-window-resize-native.js`
from the repository root to check GTK menu key handling. For an installed app
with managed controls enabled, focus the main Spark surface. Press F10 and
then Escape to dismiss the menu. Reopen it with F10 and press Down then Enter
to open a single **Updates…** dialog. Verify that menu navigation never
triggers scene actions. In a game, hold a movement key, press F10 and release
the key while the menu is open. After dismissal, movement should have stopped.
Repeat on the shared GTK display and the standalone X11 path.
