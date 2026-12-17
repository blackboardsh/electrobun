# Thunder VM checks

The first Linux and Windows backends run the same Hop module as macOS.
Use a graphical session. The host creates two native child views and a
sandboxed system webview. The animated child renders triangles with a depth
buffer. For the root UI, Windows and Linux upload premultiplied RGBA pixels
from the Electrobun UI CPU renderer. macOS uses the Metal UI pipeline.

## Software rendering

The Hop host selects a presenter independently for each surface. When GPU
initialization fails it sends the UI engine's CPU image to Core Animation,
Windows GDI or X11. Thunder v1 triangles use a software depth buffer and
perspective-correct colors. This path skips triangles crossing the eye
plane and limits scene buffers to 32 megapixels. System webviews retain
their own renderer. A working desktop session is still required.

Use the triangle fixture to check the built-in CPU renderer. For Clouds,
expect the controls to remain usable with the shader scene absent in forced
CPU mode. To exercise programmable passes on a software graphics driver
such as WARP or Lavapipe, leave the override unset.

To test the built-in renderer, set `HOP_FORCE_CPU=1` in the environment before starting
the fixture or the smoke command (`$env:HOP_FORCE_CPU='1'` in PowerShell).
Look for both `Thunder CPU UI` and `Thunder CPU scene` followed by
`Hop smoke passed`. Unset the variable for normal selection. On Linux
you can also set `VK_DRIVER_FILES=/nonexistent` without forcing CPU to
test recovery from a missing Vulkan driver. Run the rasterizer checks in
this directory with `c++ -std=c++17 software_test.cpp -o /tmp/hop-raster && /tmp/hop-raster`.

## Build the fixture

Start in the Electrobun checkout. The matching Git branch for Electrobun,
Hutch and Dash Cloud is `hop/thunder-vm`. Only Electrobun is needed for the
direct smoke test. Use Zig 0.17.0, Git, Python 3.9 or newer, Node 24 and npm.
The build uses ZIG, then zig on PATH, then package/vendors/zig. Git fetches
the pinned zwasm source and, on Linux targets, the Vulkan headers into an
ignored build directory. The Windows ARM64 build applies the zwasm probe's
existing exception-context patch to that private copy.

Use a local devkit for the **same OS and architecture** as the VM. Select
the directory containing libNativeWrapper.so or libNativeWrapper.dll.
The wrapper must expose the GPU UI callbacks, including wgpuViewSetUIHandlers
and wgpuViewGetMetrics. Keep its dependency libraries available to the
system loader. The build copies the wrapper and common adjacent dependencies
into a private fixture. It rebuilds Electrobun Core from this checkout.

### Windows

Use a current Windows desktop with the WebView2 runtime. The D3D12
backend tries WARP if creating a default device fails. The D3D shader
uses the system D3DCompiler_47 library.
The Windows tray uses the starter's `icon.ico`. The smoke run waits up to
ten additional seconds for both panes and frame delivery on a cold start.
It minimizes the window and invokes the tray's Show action. Look for
`Tray restore passed` before `Hop smoke passed`.

```powershell
npm ci --prefix package/src/browser/hop
python package/src/hop/native/build-target.py --devkit "C:/path/to/windows-devkit" --smoke
```

### Linux

Use X11 or XWayland with a working DISPLAY, GTK and system WebKit.
For Vulkan, install libvulkan.so.1 with an Xlib-capable ICD. Mesa lavapipe can provide software
Vulkan in a VM. The smoke command sets GDK_BACKEND=x11. Native Wayland
surfaces are outside this first pass. Install naga-cli 30.0.2 for the
build-time WGSL to SPIR-V translation.

```sh
cargo install naga-cli --version 30.0.2 --locked
npm ci --prefix package/src/browser/hop
python3 package/src/hop/native/build-target.py --devkit /path/to/linux-devkit --smoke
```

### Cross-build

Omit --smoke and --devkit to build the runner, core and app resources only.
Select --os windows or --os linux and --arch aarch64 or --arch x86_64. For
macOS targets run on a Mac with Xcode tools and naga-cli installed.
The fixture is under package/src/hop/native/build/targets/TARGET/fixture.
The bin directory holds the host libraries and executable. Resources holds
main.wasm, view.html, style.css and icon.ico on Windows or icon.png elsewhere. These fixtures are for
development, with no signing, installer, or deployment step.

## Verify

1. The smoke run must log `Hop ready`, two pane sizes, counter and theme
   changes, `Surface resize passed` and `Hop smoke passed`. On Windows and
   Linux check the UI and scene frame counts. The smoke test checks input
   dispatch and presentation. Visual inspection still matters.
2. Run the fixture's bin/hop or bin/hop.exe without arguments for interactive
   testing. On Linux keep GDK_BACKEND=x11 and put the fixture's bin directory
   on LD_LIBRARY_PATH. Verify the dark panel, drag hint, cube orientation,
   inertia and hidden faces. Resize, minimize and restore. Check the counter,
   tray checkbox, and system webview. Offline navigation can use the fallback.
   On Linux, click a link in the right pane. A navigation commit alone can
   pass while the root X11 window still covers WebKit. Shrink and grow the
   window without moving the pointer over the controls. Check that the gap,
   drag hint and bottom margin repaint without another click, and drag the
   cube again to verify that the root input window does not intercept it.
3. Record the VM architecture, graphics driver, wrapper version, and first
   failing log line. For X11 failures check that both XID and Display are
   available. For Windows check the HWND and the DXGI presentation result.
   Driver errors include a source line and VkResult or HRESULT.
4. For integration with Dash, return to the matching Dash Cloud checkout
   and follow unkernal/README.md. The authenticated local download service
   currently packages macOS ARM64 only.

## Indexed rendering checks

In a checkout with the browser SDK dependencies installed, run the following
from `package/src/hop/native`. Supply an existing fixture built for the
current system. Use a scratch copy so the starter stays available.

```sh
c++ -std=c++17 indexed_test.cpp -o /tmp/hop-indexed && /tmp/hop-indexed
node ../../browser/hop/test-indexed.mjs /tmp/texture.wasm /tmp/layers.wasm
cp -R "$FIXTURE" /tmp/hop-indexed-fixture
cp /tmp/layers.wasm /tmp/hop-indexed-fixture/Resources/main.wasm
cd /tmp/hop-indexed-fixture/bin
export GDK_BACKEND=x11 LD_LIBRARY_PATH="$PWD"
./hop --smoke
HOP_FORCE_CPU=1 ./hop --smoke
```

Launch the same guest without `--smoke` in each mode. It draws two instances
of one textured square. The right instance has red, green, blue and pink
quadrants. The left instance has the same pattern under a translucent
white layer. The shader lights both with half-strength green. Check that the
shared diagonal has no seam and the two instances stay separate on resize.
The texture guest draws a single square, reads the pointer and arrow/space
keys, and disposes and reuploads resources while pressed.

For WebGPU pixel checks, serve `package/src/browser/hop` on localhost with
the texture guest as `texture.wasm`. From a page at that origin run the
following in the developer console.

```js
const { verifyIndexedGPU } = await import('/test-indexed-gpu.mjs')
await verifyIndexedGPU(await (await fetch('/texture.wasm')).arrayBuffer())
```

## Experimental Apple silicon JIT

Use `--hop-jit` with `build-target.py --os macos --arch aarch64`, or set
`HOP_JIT=true` for `build.sh`. This patches the pinned zwasm checkout in
the build directory to let the linker dispatch typed host imports and
call the five-argument Thunder frame export. Use a separate output
directory for the experiment. The UI-only runner stays interpreted.

For a matched Flocking comparison use the same optimized main.wasm,
2,600 agents, the same window size and a fixed pointer. Count completed
updates when the simulation cursor wraps. The on-screen redraw count
can include partial neighbor scans. Test local development builds only.
Hardened distribution signing and JIT entitlements have not been verified.

## Application registry

Run `sh test-applications.sh` on Linux. The fixture isolates XDG discovery,
checks hidden entries and launches a marker program through GIO.

On a Windows desktop, run `zig c++ -std=c++17 -nostdinc++ -nostdlib++ applications_test.cpp -lshell32 -lole32 -luuid -o applications_test.exe`
and then `.\applications_test.exe`. This checks Shell enumeration and passes
the resolved registered item to a test receiver instead of launching an app.
