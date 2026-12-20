# Electrobun UI core

Electrobun's Zig UI engine lays out a subset of HTML and CSS with fine-grained
reactivity. Desktop apps can render directly to GPU surfaces. TypeScript uses
the C ABI through FFI. Zig can compile the engine directly into the app.

Spark OS and the experimental mobile hosts run the engine as WebAssembly.
Mobile apps use a system webview to host this renderer or to display a local
HTML interface. GPU UI surfaces expose a semantic tree for assistive controls.
See [layout comparisons and accessibility checks](PARITY.md) for coverage and
remaining work.

The engine is experimental on macOS, Windows, and Linux (X11), on x64 and
ARM64. macOS uses system text/image services; Windows and Linux use portable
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
| Text | `text/*.zig` | CoreText on macOS; portable OpenType shaping/rasterization on Windows/Linux; font fallback, supported color emoji |
| Paint | `paint.zig` | stacking contexts/z-index, clips, transforms, opacity/filter layers, shadows, gradients (linear/radial/conic), borders (per-side, dashed/dotted), decorations, hit regions |
| Render | `render/gpu.zig` + `ui.wgsl`, `render/cpu.zig` | instanced SDF quads on Dawn; CPU twin with identical math for tests / headless / fallback; backdrop-filter, blur |
| Input | `events.zig` | hit testing, hover/active/focus(-visible/-within), bubbling, wheel scroll, Tab order, form-control behaviors, select popups, text editing with undo, IME composition |
| Motion | `anim.zig` | CSS transitions (interruptible, reversal shortening), `@keyframes`, velocity-preserving springs |
| Reactivity | `reactive.zig`, `template.zig`, `app.zig` | signals/computeds/effects in the core; HTML templates with `{expr}`, `if/else`, keyed `each`, `bind:value`, components + slots; comptime-bound Zig apps |
| A11y | `a11y.zig` | semantic tree → NSAccessibility (macOS) or UI Automation (Windows); tree inspection on every platform |
| Media | `images.zig`, `svg.zig` | ImageIO/CoreGraphics on macOS; portable PNG/JPEG/GIF/BMP decode and SVG rasterization on Windows/Linux |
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
hidden. Bullets, quotes and task markers render as glyphs. The document and
caret offsets still refer to the original UTF-8 bytes. Clipboard text follows
the visible selection. Editing and switching modes preserve undo history.
Plain `markdown` keeps styled source markers visible. Set `markdown="false"`
to edit unformatted source. Visual mode hides table separators and matching
code fences. Tables respect column alignment. Click an empty cell to edit it,
or use Tab and Shift+Tab to move between cells. Copying across cells produces
tab-separated text. Cells stay on one line. Wide tables and fenced code
scroll horizontally. Switch to source mode to edit the delimiters directly.

In the browser call `panel.markdownMode(selector, 'visual')` to enable this
view. Read the current destination with `panel.markdownCurrentLink(selector)`
and apply an address with `panel.markdownSetLink(selector, href)`. An empty
address unlinks the label. Native hosts use `ix.markdownCurrentLink(id, arena)`
and `ix.markdownSetLink(id, href)`. Check that the document and selection are
unchanged before applying an asynchronous edit. Opening a link is a separate
host decision. The engine never fetches link targets.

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
