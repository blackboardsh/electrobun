# Electrobun UI core

Electrobun's Zig UI engine lays out a subset of HTML and CSS with fine-grained
reactivity. Desktop apps can render directly to GPU surfaces. TypeScript uses
the C ABI through FFI. Zig can compile the engine directly into the app.

The experimental [native iOS host](../mobile/gpu/) compiles the engine into
the app and submits its frames directly to Metal. Spark OS and the mobile
webview hosts can run the engine as WebAssembly. GPU UI surfaces expose a
semantic tree for assistive controls.
See [layout comparisons and accessibility checks](PARITY.md) for coverage and
remaining work.

The engine is experimental on macOS, Windows, and Linux (X11), on x64 and
ARM64. macOS and iOS use system text and image services. Windows and Linux use portable
Zig implementations. Linux has no native Wayland host or native accessibility
bridge yet, and its WGPU surfaces commonly do not support transparency. The
portable text backend does not yet implement bidirectional reordering,
complex Arabic/Indic shaping, or variable-font instances. See the
[platform support and limitations](https://docs.electrobun.dev/electrobun/apis/ui/overview/#platform-support).

See [GPU UI comparisons and acceptance tests](PARITY.md) for responsive layout checks and cross-host priorities.

## What's in here

| Area | Module | Notes |
|---|---|---|
| DOM | `dom.zig`, `html.zig` | retained tree, u32 ids, dirty bits, forgiving HTML5-ish parser |
| CSS | `css/*.zig`, `style.zig`, `ua.css` | selectors L4 subset (`:is/:where/:not/:has`, nth), nesting, `@layer`, `@media` (incl. range syntax), `@supports`, `@property`, `@keyframes`, `var()`, `calc/min/max/clamp`, oklch/lab/hsl colors — enough for Tailwind v4 output |
| Layout | `layout.zig`, `inline.zig`, `grid.zig` | block (margin collapsing), inline formatting (wrapping, baselines, ellipsis, line-clamp), flexbox (full §9 algorithm), grid (tracks, fr, minmax, repeat/auto-fill, placement), absolute/fixed, replaced elements, per-node layout caching |
| Text | `text/*.zig` | CoreText on macOS and iOS, portable OpenType shaping/rasterization on Windows/Linux, font fallback and supported color emoji |
| Paint | `paint.zig` | stacking contexts/z-index, clips, transforms, opacity/filter layers, shadows, gradients (linear/radial/conic), borders (per-side, dashed/dotted), decorations, hit regions |
| Render | `render/gpu.zig` + `ui.wgsl`, `render/cpu.zig` | Instanced SDF quads on Dawn or an external presenter such as Metal on iOS. The CPU renderer uses the same math for tests, headless rendering and fallback. |
| Input | `events.zig` | hit testing, hover/active/focus(-visible/-within), bubbling, wheel scroll, Tab order, form-control behaviors, select popups, text editing with undo, IME composition |
| Motion | `anim.zig` | CSS transitions (interruptible, reversal shortening), `@keyframes`, velocity-preserving springs |
| Reactivity | `reactive.zig`, `template.zig`, `app.zig` | signals/computeds/effects in the core; HTML templates with `{expr}`, `if/else`, keyed `each`, `bind:value`, components + slots; comptime-bound Zig apps |
| A11y | `a11y.zig` | semantic tree → NSAccessibility (macOS) or UI Automation (Windows); tree inspection on every platform |
| Media | `images.zig`, `svg.zig` | macOS and iOS use ImageIO and CoreGraphics, including WebP previews. Windows and Linux use portable PNG, JPEG, GIF and BMP decoders plus an SVG rasterizer. WebP previews require an installed WebP codec for Windows Imaging Component on Windows or system libwebp on Linux. Animated images show their first frame. |
| ABI | `capi.zig`, `host/electrobun.zig` | `ebui_*` functions, batched command buffer, event queue; host for Electrobun WGPU views |
| Components | `components/electrobun.css` | `eb-*` design system (buttons, inputs, switch, tabs, cards, dialogs, menus, toasts, tables …) — plain CSS, also works in browsers |

## Using it

* **TypeScript (Electrobun main process):** `import { createUIWindow } from "electrobun/main/ui"`
  with `jsxImportSource: "electrobun/main/ui"`. The warren DOM renderer runs on a
  DOM-compatible shim, so the same JSX renders in a webview. See `templates/bun-ui`.
* **Zig:** `const ui = @import("electrobun_ui");` — see `examples/todo.zig` (struct with
  `ui.Signal`/`ui.List` fields + an HTML template + CSS).
* **Any language:** the C ABI in `src/capi.zig` (templates + named signals/handlers need no
  callbacks across the boundary).

### Supply a native text renderer per mount

Desktop Bun apps can pass `createTextRenderer` to `createUIWindow`, `createUIView`
or `createUI`. The factory runs on the JS thread once per mount. Omit it or
return `null` for the platform backend. Existing JSX, layout, clips, scrolling
and paint order work the same way on both paths.

For example, an application can export a constructor and destructor from
its own native library using [the version 1 C interface](text_renderer.h).

```ts
import { dlopen, suffix } from "bun:ffi";
import { createUIWindow } from "electrobun/main/ui";

const fonts = dlopen(`./fonts.${suffix}`, {
  createRenderer: { args: [], returns: "ptr" },
  destroyRenderer: { args: ["ptr"], returns: "void" },
});

createUIWindow({
  createTextRenderer() {
    const ptr = fonts.symbols.createRenderer();
    if (!ptr) return null;
    return { ptr, dispose() { fonts.symbols.destroyRenderer(ptr); } };
  },
}, () => "Hello");
```

Return a fresh, valid `EbuiTextRenderer *` with stable IDs for each mount.
The renderer supplies font resolution (up to 32 CSS families), metrics and
shaping in CSS pixels, and rasterization in device pixels. It manages its own
fonts and fallback. CSS font registration is unavailable with this backend.
Use finite metrics, byte offsets into the supplied UTF-8 text for clusters,
and tightly packed A8 or premultiplied BGRA glyphs up to 1022 × 1022 pixels.
An empty bitmap represents a glyph with no ink. The CPU cache and GPU atlas
request pixels only on cache misses. The host owns the render pass and device.

Only use trusted native code. Callbacks may execute on the render thread
under the UI lock. Calling JS (including Bun JSCallback) or reentering the UI
can deadlock. Keep the library and callback table alive until `dispose`,
called once after native teardown or a failed mount. The plugin owns all
returned memory. Run `zig build test -Dtest-filter="custom text renderer"`
for a working callback table and clipping, scrolling and cache checks.

### Updating an image in place

Use a stable source such as `<img src="slot:preview">` in a template. A
missing `slot:` key stays empty and never triggers a file read. Update the
slot under the same lock used to change other UI state.

- Native Zig uses `try ui.images.setPixels("slot:preview", width, height, premultipliedRGBA)`.
  Pass packed, premultiplied RGBA8 bytes. The store copies them, retains
  the image ID across replacements and updates its texture version.
  Call `ui.images.removePixels("slot:preview")` to release the pixels.
- In the browser, call `surface.setImage("slot:preview", width, height, imageData.data)`
  on the result of `mountUI`. Pass straight RGBA8 bytes from a Uint8Array
  or Uint8ClampedArray. The engine premultiplies a copy. Call
  `surface.removeImage("slot:preview")` to clear it.

Each document has independent slots. A size change updates intrinsic image
layout. Replacing pixels of the same size only requests paint.

## Developing

```
zig build test                      # unit tests (style, layout, events, templates, a11y, ABI…)
zig build -Doptimize=ReleaseFast    # tools: shot (CPU → PNG), gpushot (Dawn → PNG + CPU diff), devhost, todo
zig-out/bin/devhost page.html --dawn path/to/libwebgpu_dawn.dylib   # live-reloading window
```

### Checking Metal presentation on macOS

[abner reported a magenta flash on open and resume](https://github.com/blackboardsh/electrobun/issues/662)
and [verified that waiting for GPU completion removed it](https://github.com/blackboardsh/electrobun/pull/663).
The UI host waits only for the last drawable write to be
[scheduled](https://developer.apple.com/documentation/metal/mtldrawable/present()).
It uses the [Dawn Metal interop function](https://github.com/google/dawn/blob/75beadd1f3ab1c541ae743ef943480f434983a4e/include/dawn/native/MetalBackend.h#L41-L47)
when the Metal device and presentation functions come from that same library.
Other libraries keep the standard WebGPU path.

When updating Dawn, run the export check with the staged library on both Mac
architectures. Check its signature in `dawn/native/MetalBackend.h` too.

```sh
ELECTROBUN_UI_TEST_DAWN=/absolute/path/to/libwebgpu_dawn.dylib zig build test -Dtest-filter="Dawn Metal"
```

For a live check, open the Bun UI template, let it idle, hide and restore it,
then animate a view. Inspect the first drawable after each transition. A
screenshot from the renderer's offscreen target cannot verify presentation.

### Checking idle Dawn views

An idle, focused insertion point needs one frame per blink. At the end of
the frame, the Dawn host can call the optional native function
`bool wgpuViewRequestFrameAfter(AbstractView *, uint32_t delayMs)` on the
event thread. A delay of 1–500 ms arms a single wakeup through the normal
frame pacer. A new deadline replaces the previous one. An ordinary frame
request takes priority, and detachment must cancel pending work. The timer
belongs to the native view and must never retain a Zig callback context.
Older wrappers and rejected deadlines use refresh-paced requests.

Run `zig build test -Dtest-filter="Dawn caret"` and check a native text
input. Typing and animation should wake immediately. Selecting text or
blurring should stop blinking. Hide and restore the view, then detach and
reattach it while a blink is pending.

### Checking Dawn resource ownership

The Electrobun host shares one instance and device across views. Each view
owns its surface and renderer once registered. A failed attachment releases
its partial resources and leaves other views usable. A presenter supplied by
the caller remains with that caller until registration succeeds.

Adapter, device and readback waits are bounded. A timeout ends the wait but
the callback may still run on a later event pump or during
[Dawn shutdown](https://github.com/google/dawn/blob/75beadd1f3ab1c541ae743ef943480f434983a4e/src/dawn/native/EventManager.cpp#L243-L251).
Keep the library loaded while the instance is alive. The callback keeps a
reference to its small result record until delivery, including cancellation.
It must be able to discard a late handle after the caller returns.

Run `zig build test -Dtest-filter=Dawn` for handle accounting, injected
creation failures, callback delivery and retry coverage. With the packaged
runtime, repeatedly attach two views and alternate captures and teardown.
The surviving view should keep rendering its own image.

### Reviewing native host changes

Review the OS wrapper and the UI host together. A passing renderer test does
not exercise the native event loop, focus handling, or window destruction.
For changes across this boundary, spell out these contracts in the review:

- **Thread and lock order:** dispatch to the OS event thread before acquiring
  `capi.lock`. Do not hold that lock while synchronously waiting for the OS
  thread, including native handle lookup and handler registration/removal.
  Check nested callers as well as the immediate function.
- **Callback lifetime:** retire the attachment's callback token under the lock
  before unregistering native handlers or freeing the view. A queued callback
  must resolve a live attachment, never dereference a retired view or acquire
  a newly allocated view through a reused address.
- **Event ordering:** distinguish an OS notification from a request to change
  state. Stale focus notifications must not initiate another focus transfer;
  deferred navigation must not overwrite a newer request.
- **Completion:** a setter returning is not proof that animation, layout, or
  presentation has completed. Tests issue the action once, observe the required
  state within a deadline, and retain the actual failing observation. A later
  screenshot is separate evidence.

The lock-order and stale-callback regressions live in
[`src/capi.zig`](src/capi.zig) and
[`src/host/electrobun.zig`](src/host/electrobun.zig). The Kitchen native UI suite
also exercises repeated creation and destruction of animated windows. Keep a
regression that fails without the fix; a longer timeout alone is not evidence
that a runtime defect is resolved.

Validate native host changes on macOS, Windows, and Linux with the
[`VM test matrix`](../../../.github/workflows/test-vm.yml), in addition to
[`UI core tests`](../../../.github/workflows/ui-core.yml). Use
[`source desktop smoke diagnostics`](../../../.github/workflows/source-desktop-smoke.yml)
for focused visible interactions while developing. The
[publication acceptance tests](../../../BETA_RELEASE.md) still run after
publication and verify the artifacts users actually download.

### Code editor minimap and syntax colors

Add `minimap` to a code textarea to show an overview in the same GPU UI surface.
Click the overview to scroll or drag the shaded viewport. These gestures keep
the selection and horizontal scroll position intact. The strip uses up to
120 logical pixels and disappears below 192 pixels of available editor width.
Set `minimap="false"` or remove the attribute to reclaim that space.

```html
<textarea data-code-editor data-language="typescript" wrap="off" minimap
  data-syntax-theme="FF9CC6 8FDC7A FFD46B 8CC3FF 77768A FFD700 DA70D6 179FFF C3C2CD"
  aria-label="Source code"></textarea>
```

The optional theme accepts space-separated six-digit RGB values for keywords,
strings, numbers, types, comments, three levels of bracket colors and an optional
delimiter color. The text and minimap share these colors. An empty or invalid
theme restores the default palette. Highlighting uses the built-in lexer for
JavaScript, TypeScript, AssemblyScript, Zig and Rust. It does not require a
language server.

### Merge controls for code editors

Use the shared editor command `conflict` to select the next complete Git
conflict. Selection wraps at the end of the buffer. With the caret or
selection inside a conflict, `current`, `incoming` and `both` keep the
upper side, lower side or both in order. Each edit takes one undo step.
Outside a conflict these commands first select a region. Diff3 base lines
are excluded. Incomplete or nested markers require manual editing.

Native controls use `Interaction.editorCommand`. The browser component
exposes `editor.hasConflict()` and `editor.command('conflict', '')`.
These actions only change the editor buffer. Saving and staging belong to
the application.

### Native file tree drops

Use `<file-tree rows={items} ondrop={moveItem}></file-tree>` to opt into
dragging rows inside one tree. After five pixels of movement, releasing
the primary button calls the handler with the source key in `event.drag_key`
and the row under the pointer in `event.data`. Empty target data means the
tree background. Reserve the empty key for the root. Both strings last
through dispatch. Copy them before scheduling asynchronous work.

Resolve the target folder in the application and check permissions before
changing any files. Dash treats `event.mods.alt` or `event.mods.ctrl` as a
copy request. A drag leaves selection and expansion alone. Escape, replacing
the rows or dropping on the source row cancels the drop.
Style `.eb-row[data-drop-target]` to highlight the current destination.

Releasing outside the tree cancels by default. To open a dragged file in
a pane, use `<file-tree external-drop rows={items} ondrop={handleDrop}></file-tree>`.
Check `event.external_drop` first. For an outside release, only the source
tree receives the drop. Use `event.x` and `event.y` in logical window
coordinates to find a valid target. Ignore releases over unrelated controls.
Outside releases also have empty `event.data`, so treating them as tree
background drops can accidentally move files to the root.

### Releasing outside the view

For an internal drag that may cross into another window, set
`draggable="true" data-drag-out="external"` on the source. Moving outside
keeps the gesture active. A primary-button release outside the viewport
sets `dragend` data to `"external"` (Spark event `value`). Escape, focus
loss and cancellation still report `"none"`. Reentering and dropping on an
accepted target keeps the usual `"move"` or `"copy"` result. The host must
validate the destination. This mode never exports data to the OS.

### Dragging plain text to another application

A retained element with `draggable="true" data-drag-out="text/plain"`
can offer plain text during a real mouse drag. Keep the text out of
attributes and authorize the source at drag start. Use `copy` or
`copyMove`. The latter permits a move cursor without deleting anything.
Private controls, other formats, embedded NULs and empty offers are rejected.

For the browser, pass a `dragText(app, request)` validator to `mountSpark`.
A mounted guest sends a `dragData` effect with the text and allowed operation.
Return true only for the current gesture, even if an earlier request from
the same component is still queued. The browser writes only `text/plain`
to the trusted drag event. Touch and internal pointer drags still work.

For native hosts, validate the same effect and call
`ui.ix.offerDragText(text, operation)` while the gesture is active.
On macOS, the optional `wgpuViewTextDrag` wrapper hands off to AppKit when
a mouse drag crosses the view boundary. A per-drag token authorizes the
pasteboard item and routes a return to the original view. Cancellation and
detachment revoke it. This never writes to the general clipboard.
Other platforms and older wrappers keep internal drag handling.

Rebuild the browser engine and browser bundle together. For macOS, rebuild
`libNativeWrapper` with `native/macos/text_drag.h`, relink the application
with the updated UI Core host, and regenerate its guest. Run the focused
tests with `zig build test -Dtest-filter=drag`. The separate
`native/macos/text_drag.test.mm` probe needs Cocoa and uses a fake receiver.

### Native file drops

A native host can set `capi.NativeInput.file_drop` to handle files dragged
from the desktop. The callback receives its input context, logical x and y
in the view, and a borrowed UTF-8 path. An empty path probes whether the
point accepts file drops. Return false outside the drop target. On drop,
the host calls once per absolute path. Copy the path while holding the UI
lock and validate and read it outside the callback. An application should
treat each dropped path as untrusted and check size, type and permissions
before use. File data is never sent directly into guest code.

Rebuild both the UI Core host and `libNativeWrapper` for this hook. The
optional `wgpuViewSetUIFileDropHandler` export uses AppKit file URLs,
Windows Shell file drops, or GTK URI lists. Linux windows using standalone
CEF/X11 lack the GTK destination. Older wrappers leave file drops disabled.

### Inline code suggestions

Use `ix.setEditorSuggestion(id, expected, caret, insert)` on a focused
code editor with a single collapsed selection. Pass the document and UTF-8
byte offset captured when the suggestion was requested. The preview only
affects paint. Check `ix.hasEditorSuggestion(id)`, dismiss with
`ix.clearEditorSuggestion(id)`, or call `try ix.acceptEditorSuggestion(id, limit)`
to insert the text in one undo step. The browser surface exposes the same
methods on `surface.ui` and supplies its document limit. The host controls
keyboard shortcuts, request lifetime and authorization.

### Editing Markdown

Use `<textarea markdown="visual">` for a formatted view of a Markdown buffer.
Recognized heading prefixes, inline delimiters and link destinations are
hidden. By default, bullets, quotes and task markers render as glyphs. The
document and caret offsets still refer to the original UTF-8 bytes. Clipboard
text follows the visible selection. Editing and switching modes preserve
undo history.
Plain `markdown` keeps styled source markers visible. Set `markdown="false"`
to edit unformatted source. Visual mode hides table separators and matching
code fences. Tables respect column alignment. Click an empty cell to edit it,
or use Tab and Shift+Tab to move between cells. Copying across cells produces
tab-separated text. By default cells stay on one line. Wide tables and
fenced code scroll horizontally. Switch to source mode to edit the delimiters
directly.

Add `data-markdown-syntax` to highlight fenced blocks in either mode. Tag a
fence with JavaScript, TypeScript, AssemblyScript, Spark, JSON, Zig, Rust,
Python or shell. Common aliases such as `js`, `ts`, `py` and `sh` work too.
Untagged and unknown languages keep the default styling.

Add `data-multi-cursor` to a textarea for Alt/Option-click, Cmd/Ctrl+D
(select next occurrence), Cmd/Ctrl+Shift+L (select all occurrences), and
Cmd/Ctrl+Alt+Up/Down (add a caret above or below). Visual Markdown skips
hidden markup and link destinations when matching. Paste one line per
selection to distribute the lines in document order. Undo restores all
selections together. Escape returns to one caret.

In the browser call `panel.markdownMode(selector, 'visual')` to enable this
view. Read the current destination with `panel.markdownCurrentLink(selector)`
and apply an address with `panel.markdownSetLink(selector, href)`. An empty
address unlinks the label. Native hosts use `ix.markdownCurrentLink(id, arena)`
and `ix.markdownSetLink(id, href)`. Check that the document and selection are
unchanged before applying an asynchronous edit. Opening a link is a separate
host decision. The engine never fetches link targets.

### Styling visual Markdown

Set `--markdown-layout: blocks` on a visual textarea to format task controls,
quote borders and tables with CSS custom properties. The host receives the
same Markdown source and UTF-8 selection ranges. The controls use the same
geometry for layout, painting, pointer targets and cursor movement.

```css
textarea[markdown="visual"] {
  --markdown-layout: blocks;
  accent-color: #397db7;
  --markdown-block-gap: 0.8em;
  --markdown-task-size: 1em;
  --markdown-task-gap: 0.5em;
  --markdown-task-decoration: none;
  --markdown-quote-color: #617486;
  --markdown-quote-width: 2px;
  --markdown-quote-gap: 1em;
  --markdown-table-layout: fixed;
  --markdown-table-header-align: center;
  --markdown-cell-padding-block: 0.4em;
  --markdown-cell-padding-inline: 0.7em;
}
```

Lengths accept `px`, `em` or `0`. Theme colors accept hex values and `var()`
aliases to hex values. The remaining names below share the `--markdown-` prefix.

- `heading-scales` accepts six space-separated font size multipliers for H1
  through H6. `heading-line-height` and `heading-gap` multiply the heading
  font size. Set numeric `heading-weight` and `strong-weight` independently.
- Checked tasks use `accent-color`. Set `task-background`, `task-border-color`
  and `task-check-color` for the other colors. Use `task-check-style: stepped`
  with `task-check-size` for a pixel grid. `task-shadow-offset` moves a solid
  `task-shadow-color` shadow down and right. `task-decoration: none` keeps
  checked labels unstruck while preserving explicit strikethrough.
- `quote-border-color` sets the vertical rule. Fixed tables split available
  width equally and wrap cells independently. Explicit Markdown alignment
  takes precedence over centered headers. Set `table-border-color`,
  `table-header-background`, `table-header-weight` and a trailing `cell-gap`
  to style the grid.

### Inline images in visual Markdown

Use `<textarea markdown="visual" data-markdown-images></textarea>` to treat
each inline image as one editable item. Its alt text appears in a placeholder.
An HTTP(S) destination can show a **Load external image** button. The engine
never opens a URL, reads a file or treats a Markdown destination as a slot key.

A trusted `mountUI` host can use `panel.markdownImages(selector)` to read the
current UTF-8 byte ranges, alt text, titles and destinations. Pass a handle to
`panel.markdownImageBounds(selector, image)` for the last laid-out rectangle
in panel coordinates. `panel.markdownImageAt(selector, x, y)` returns a handle
only over an enabled action.

When a user presses and releases on the same action, compare `image.occurrence`
on both events and reject drags. Validate the destination in the host before
requesting any bytes. Use `panel.setMarkdownImage(selector, image, "loading")`
during decoding, then attach the result under a unique key.

```js
const slot = 'slot:note-' + image.occurrence
panel.setImage(slot, width, height, rgba)
if (!panel.setMarkdownImage(selector, image, 'loaded', slot)) {
  panel.removeImage(slot) // The user may have replaced the image.
}
```

Use `"failed"` to offer a retry, `"blocked"` to hide the action, or `"initial"`
to return to the placeholder. Release unused pixel slots with
`panel.removeImage(slot)` and cancel pending requests when leaving the document.
Edits before or after an image preserve its handle. Removing the image,
replacing the document or leaving visual mode invalidates it. Two occurrences
of the same destination always have distinct handles. Copying an image places
the original Markdown on the clipboard. Pasting that text creates a new
placeholder, even when it replaces an identical image.

Zig hosts can enumerate `ui.ix.markdownImages(id, null)`, use
`ui.ix.markdownImageAt(id, x, y)` and `ui.ix.markdownImageBounds(id, index)`,
and bind a previously registered slot with
`ui.setMarkdownImage(id, index, start, end, .loaded, slot, occurrence)`.
Copy borrowed metadata before queueing asynchronous work and check the
current range and occurrence ID on completion.

### Markdown in read-only transcripts

Use `<textarea readonly markdown="ranges" data-follow-tail>` to combine
independent Markdown messages and literal text in one selectable viewport.
Supply the original UTF-8 text to `Interaction.setViewport`. For each
message, include a `TextRun` with byte offsets `start` (inclusive) and
`end` (exclusive) and leave both colors null. The browser equivalent is
`surface.viewport(selector, text, [start, end, -1, -1])`. For multiple
runs, concatenate the four-number tuples in source order. Runs must be
nonempty, nonoverlapping and aligned to UTF-8 boundaries.

Each neutral run has its own Markdown context. Colored runs and gaps stay
literal. This lets a log keep styling for errors and prevents an unfinished
code block from affecting later messages. Markdown preserves source markers
and selection offsets. Use `markdownLinkAt` for link hit testing and decide
which URLs to open in the host. GPU UI does not fetch destinations.
