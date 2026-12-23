# Spark browser prototype

Run from the Electrobun checkout with Zig 0.17.0 and Node 24. Set ZIG to the absolute path to Zig if the pinned vendor toolchain is outside the worktree.

```sh
package/src/ui-core/build-browser.sh
cd package/src/browser/hop
npm ci
node test.mjs
node test-compiler.mjs
node test-bindings.mjs
node build.mjs
```

For the optional GPU readback test, serve package/src on loopback with `python3 -m http.server 48179 --bind 127.0.0.1` and open /browser/hop/test-gpu.html in a WebGPU browser. It uses the browser adapter directly. The other test checks a real compile, diagnostics, template, pointer and keyboard dispatch, signal update, resize and recompilation.

The build stages a browser-only kit at package/dist/api/hop. Point the local Dash build's HOP_DEVKIT at package/dist. This deliberately avoids shipping a native devkit or touching Hutch.

## Current boundary

The compiler Worker uses the stock AssemblyScript frontend with a virtual resolver for project .ts files and the Spark SDK. The guest Worker receives a compiled module. The host supplies window and tray actions, reactive text and numbers, field values, browser navigation, input and Thunder rendering. The optional `runtime.desktop(files)` adapter supplies virtual desktop services. Its snapshot carries bundled assets, and its event state contains text clipboard contents and application names. The worker sends commands back to the shell. Without this adapter, desktop imports such as `openWindow` are rejected. The guest has a 16 MiB memory maximum and a two-second response deadline. Each launch owns a disposable guest and a separate UI engine instance. This is for trusted local edits. The shell still processes templates and CSS on its own thread.

The host mounts view.html and style.css. Use onclick={bump} with a named zero-argument export. The SDK uses AssemblyScript's UTF-16 strings. The guest writes numeric state through signal(name, value). A headless module can omit the Spark SDK entirely. There is no npm resolution, general-purpose filesystem or async task scheduler.

GPU UI uses the same Zig template engine, portable text backend, frame builder and WGSL as desktop. The browser adapter draws images and nested CSS opacity groups on WebGPU. Each document owns its image bindings, so updating one panel can reuse the other panels’ textures. Opacity groups reuse one canvas-sized texture per nesting level. Filters, backdrops, groups beyond eight levels or 128 MiB of scratch textures, oversized images and embedded surfaces use CPU rendering. The CPU renderer also works without WebGPU. The starter includes a subset font. The icon belongs to the shell. Input includes pointer events, keyboard navigation and typed text.

## Embedded views

The starter declares one `<gpuview id="scene"></gpuview>` and one `<webview src="https://en.wikipedia.org/wiki/Special:Random"></webview>`. The GPU UI layout supplies their content boxes in logical pixels. The cube uses browser WebGPU with a Canvas 2D fallback. The app owns its scene in starter/cube.ts. See [Thunder and Thumper](../../sdks/hop/README.md). The host supplies runtime.webview and returns a cleanup function. Views attach after launch and dispose on relaunch. This first version supports one of each, rectangular placement and webview navigation without transforms.

## Tray actions

Call tray("Show Hello Spark") to register a restore command. Add trayItem("Reset Counter", "reset") or trayCheckbox("Dark Mode", "toggleDark", dark) using the name of a zero-argument export. Call trayCheckbox again with the same handler to reflect changed state. The starter also publishes a numeric dark signal which changes the template class without reloading the app.

## Accessibility

Spark GPU UI uses the engine's computed accessibility tree for both top-level and child windows. The browser keeps a transparent semantic layer over the canvas. Labels, control states, editable values and reading order come from the same tree as the native adapter. Assistive actions use the UI engine's existing callbacks. Pointer input still targets the visible canvas. Rebuild both ui.wasm and runtime.js to enable this layer.

After building the browser kit, set `MOBILE_PLAYWRIGHT` to the installed Playwright package directory and run `node test-accessibility.mjs`. It checks Chromium's accessibility tree and exercises the controls in Chromium and WebKit. This test doesn't verify a particular screen reader or mobile accessibility service.

### Editing Markdown

Use `<textarea id="body" markdown></textarea>` for editable Markdown.
GPU UI styles headings, lists, emphasis, strikethrough, quotes, code and links.
The delimiters are dimmed and remain editable. The field stores the original
Markdown. It does not interpret HTML or load link targets.

```js
panel.markdownCommand("#body", "bold")
panel.markdownMode("#body", false) // raw source
panel.markdownMode("#body", true)
const markdown = panel.field("#body")
```

Formatting operates on the selection and creates one undo step. Available
commands are `bold`, `italic`, `strike`, `code`, `link`, `heading`, `quote`,
`bullet`, `ordered`, `task`, `undo` and `redo`. The primary modifier with B or I
applies bold or italic. In Zig call `ui.ix.markdownCommand(id, "bold")`.
Set the field's `markdown` attribute to `"false"` for source mode and
`"true"` for visual mode. Use `white-space:pre-wrap` to wrap prose.

Click the bracketed marker in a task such as `- [ ] Review` to toggle it in
one undo step. In a pointer handler, call `panel.markdownLinkAt("#body", x, y)`
with panel-local coordinates to get the URL under a visual link label.
The result is a string or null. Native `ui.ix.markdownLinkAt(id, x, y)`
returns a borrowed slice valid until the next layout. Copy it before
queueing work. GPU UI never opens the destination itself. Validate URLs
and require an explicit user gesture before opening links in the host.

### Redrawing small regions

A standalone Spark surface can update up to eight separate rectangles in one frame. For example, highlighting a sidebar item and a distant tab leaves the space between them untouched. The renderer merges overlapping or nearby regions when that costs less than separate draws. Resizing, changing scale, large changes or effects that require sampling neighboring pixels can trigger a full redraw.

The CPU renderer keeps its pixels and copies changed regions to Canvas 2D. Custom software hosts can read `frameDamageCount()` and `frameDamageRects()` after `frame()`. Each rectangle is four consecutive unsigned 32-bit values in device pixels, ordered x, y, width, height. Read the current Wasm memory buffer and consume the rectangles before switching documents or drawing another frame. Zero regions means the retained destination already matches. If the destination was cleared, copy the full framebuffer. The older `frameDamage()` returns the enclosing rectangle.

WebGPU allocates a backing texture on demand for sparse changes. It updates changed primitive ranges and clips drawing to affected regions. Presenting still copies the complete texture to the browser. The engine advances animation time on the CPU. Eligible gradient animations reuse the paint list and patch the gradient coordinates in the existing GPU batch.

### Sharing a canvas between trusted GPU UI panels

Use `createWindowRenderer(host, kit)` from `components/surface.js` for a
window with several opaque panels. The host must be positioned and sized.
Pass the returned object as `windowRenderer` in each panel's `mountUI`
options. Give the full-window background layer 0 and child panels layer 1.
Each panel needs a positioned element within the host for input and
accessibility. Use the same font data object for a given family throughout
the window.

The panels share a WebAssembly heap, font cache and renderer. Each document
has independent fields, handlers, CSS and accessibility state. Only use this
for panels belonging to the same trusted application. Keep guests isolated.

For panels inside scrolling containers, pass `clipTo: [scrollContainer]`
in the panel's `mountUI` options. Include outer clipping ancestors as needed.
The renderer tracks scroll and resize events for those elements, preserving
the panel's layout and limiting painting to their shared visible area.

To display decoded pixels, use an element such as `<img src="slot:preview">`
and call `panel.setImage("slot:preview", width, height, rgba)` with packed,
straight-alpha RGBA8 bytes. The panel copies them. Reuse the same key to
replace the image and call `panel.removeImage("slot:preview")` to release it.
Keys are local to a document. Native Zig callers pass premultiplied RGBA8
to `ui.images.setPixels` and release the binding with `ui.images.removePixels`.

Call `panel.scrollTo("#viewport", 0, 0)` to reset a scrollable region after
resizing its content. Coordinates are in logical pixels and clamp to the
current layout. The method returns true when the scroll position changes.

To switch palettes without remounting an editor, define CSS rules such as
`body.light { --paper: #fff }` and use `var(--paper)` in descendant styles.
Call `panel.bodyClass("light")` on the object returned by `mountUI`. This
replaces that document's body classes. Use a space-separated string for
multiple classes and an empty string to clear them. The change preserves
fields, selection and undo history. Other panels keep their own classes.

Invalidating a panel redraws its visible rectangle and any overlapping higher
layers. Call a panel's `invalidate()` after moving it without resizing it.
Layout changes redraw all panels. WebGPU retains pixels in a texture and
copies it to the canvas for presentation. If a panel needs CPU compositing,
the whole window switches to CPU for its remaining lifetime. Dispose each
panel and then the window renderer when closing the window.

Run `node test-window.mjs` with the same Playwright setup as the accessibility
test to check shared memory, independent updates and document cleanup.
