# GPU UI on iPhone

This source host runs an app's linked Spark component and the native Zig UI engine in one process. UIKit provides the safe area, keyboard and display link. A CAMetalLayer presents Thunder draws, with the retained CPU renderer available for unsupported frames. No JavaScript, WebKit, desktop native wrapper or dynamic guest library is required.

The entry point is `EBGPUViewController`. Add it to the app's window and put the resources used by the app in `spark/` in its bundle. Call `wake` when an asynchronous model change needs a frame. Rendering otherwise follows input, size changes, animation and caret deadlines. One controller owns one layer and one application. A value of 1 in `rendererBackend` means Metal drew the last frame, 2 means CPU, and 0 means no successful frame yet.

## Link an application

Use the [static component compiler](../../hop/native/aot/README.md) with a trusted Wasm input built by the app developer. Compile `engine.zig` for the matching device or simulator triple. Give the root module the following dependencies.

* `electrobun_ui` is the Zig module rooted at `../../ui-core/src/root.zig`.
* `component_device` is `../../hop/native/component_device.zig` with that same UI module as a dependency.
* `mobile_app` supplies the app's bindings and an `App` struct. The struct has a default initializer and implements `init(*Ui, resourceDirectory) !void`, `resize(width, height) !void`, `reconcile() !void`, `afterLayout() !bool` and `deinit() void`. The host keeps the struct at a stable address until shutdown. Return true from afterLayout when a geometry change requires a new guest frame.
* To call the linked guest in the app module, use `Vm.initStatic` from `../../hop/native/aot/component_vm.zig`. Keep the VM and retained patch tree in application state. Only services explicitly implemented by that app are available.

Link both archives with `EBGPUViewController.mm`, `metal.mm` and the app's own entry point. Compile as Objective-C++20 with ARC. Add the directory containing `ui.inc` to the header search path. Generate the file from the matching UI engine's `render/ui.wgsl` with `../../hop/native/shader.py`. Link UIKit, Foundation, CoreFoundation, CoreText, CoreGraphics, QuartzCore, Metal and ImageIO. The pre-existing HTML mobile template still uses the separate WebKit host.

## Validation and limits

The file headers of `controller_test.mm` and `metal_test.mm` give reproducible local commands. One exercises the UIKit controller with a recording engine, the other submits to a Metal layer and checks pixels and fallback. Verify a real linked application on Simulator and hardware before distribution.

The current input bridge handles committed text and named keys. Marked-text composition, native selection handles and accessibility projection still need device work. The host supplies no network session, account storage or remote terminal service. Use the [push SDK](../notifications/README.md) separately for apps that support notifications.
