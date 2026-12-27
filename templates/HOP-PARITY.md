# Checking Spark starters

For paired starters, compare `spark-<name>` with `<name>` at the same scale.
Capture the first painted frame, the same interaction and the state
after reopening. Check both native windows and the Dash desktop where available.
A smaller desktop may constrain the frame. Test with a large desktop first.

`node templates/test-hop.mjs` checks the requested dimensions, startup and
handler execution. Dash’s `node unkernal/tests/templates.mjs` reads the staged
catalog and checks startup, Bunny tracking and tray-only behavior. Inspect
the rendered frames separately.

## New Spark-only starters

For each of these six starters, check the name and icon in the picker. Open
the same example in Spark OS and as a desktop app. Try these interactions
with the window focused, then repeat them after resizing or relaunching.

| Starter | What to check |
| --- | --- |
| [Drift Belt](spark-drift-belt/) | Aim and fire with the pointer. Switch to keyboard controls, coast across an edge, split a rock and restart. |
| [Rally Club](spark-rally-club/) | Change the CPU difficulty, then play a local two-player match. Check serves, angled returns and the first-to-five score. |
| [Prism Break](spark-prism-break/) | Launch by tapping, steer with the keyboard, trigger a chain of stars and advance to the next mosaic. |
| [Moonfall](spark-moonfall/) | Follow the brake cue, steer onto the lit pad and compare a safe landing with a hard landing. Check fuel and retry. |
| [Cursor Bunny](spark-cursor-bunny/) | Lead the rabbit across the desktop, click through it and wait for sleep. Change size and coat from the tray. Check that the Spark OS rabbit stays inside its desktop. |
| [Light Garden](spark-light-garden/) | Mix two colors, draw a wall, erase an opening and add mist. Toggle the lighting, undo a stroke and reset the scene. |

## Other comparisons

Clouds ports Cloud Lab’s interactive renderer. Check the reference volume
hashes, formation and tour frames, inspection passes and camera controls in
web Dash. Compare the same scenes on Metal, D3D11On12 and Vulkan.

Component Studio (`spark-ui-kitchen-sink`) has three themes. Exercise the
file tree, edit the sample and scroll the virtualized log. Compare the
Spark BVH ray queries with `rust-bvh` on a native desktop.

| Original | What to compare |
| --- | --- |
| bunny | Logo edges, tilt and spring, drag versus click. Restore sparks, click destination and randomized size and placement. Spark currently uses 160 square. |
| odin-fluid-wgpu | Draw a fast arc, change tools and palettes, adjust all six sliders and reset. Replace the fixed 144 × 72 grid with adaptive detail and compare glow and native frame times. |
| bun-ui, zig-ui | Compare task creation, edit, keyboard submit, focus, filters, completion and long lists. Spark paginates. |
| tray-app | Confirm no window, order, links, tray icon and quit on each OS. |
| wgpu | Replace the triangle with the original ray-marched shader and check mouse steering and the higher sampling rate on press. |
| wgpu-threejs | In Physics Playground, drag and throw a block, change gravity and reset the pile. Check the camera, lighting and collisions. |
| wgpu-babylon | In Sky Hop, compare short and held jumps, coin collection, checkpoints and restart with pointer and keyboard controls. |
| go-maze-wgpu, rust-flock-wgpu, odin-particles-wgpu, odin-tree-wgpu, odin-alchemy-wgpu, odin-jelly-bunny-wgpu, zig-wgpu, wgpu-mlp | Compare simulation density and timing, overlay positions, pointer response, shortcuts and reset for each scene. |
| ui-launcher, ui-color-picker | Restore collapsed launcher geometry. Check shortcut, focus dismissal, result navigation, sampling, clipboard and tray behavior. |
| multitab-browser, multi-window, remote-web-app | Check independent tab history, child window lifetimes, navigation and hosted app configuration. |
| hello-world, all, ui-wgpu | Reconcile the Spark-specific cube and webview showcase with the original layouts. Check resize, composition, loading and input focus. |
| angular, react-tailwind-vite, solid, svelte, tailwind-vanilla, vanilla-vite, vue | Compare shared frontend assets in the native webview and exercise each framework’s development rebuild. |
| notes-app, sqlite-crud, photo-booth | Compare persistence across relaunch, editing and deletion, camera permission and image capture on native hosts. |
