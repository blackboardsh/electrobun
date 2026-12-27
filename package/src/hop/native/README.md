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
macOS ARM64 2.0.8-beta.17 devkit and Bun 1.4.4 for Hutch build helpers.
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

## Spark launch delivery on macOS

On an interactive Mac, run `node test-launch.mjs <native-devkit>` from this
directory. It stages and ad hoc signs a releaseSmall Spark app, directs cold
and warm opens to it through LaunchServices, then starts a second copy with
application arguments from a different directory. The app delays subscription
until after startup and verifies both `onLaunch` and legacy `onOpenURL`
delivery. The test uses a unique app identifier and cleans up its temporary
bundle and private event files. It leaves default URL and file handlers alone.
