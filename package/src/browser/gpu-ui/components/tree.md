# File tree and virtual list

[tree.js](tree.js) exports two framework-free controllers. They work with Electrobun GPU UI template slots. The host owns the file system, directory loading, focus routing and painting. No browser DOM is required.

## Wire a file tree

Create a fixed number of row slots with the same logical height. Bind each slot's label to a text value and its active and selected styles to signals. This example uses a host-supplied `paintSlot` function to update those bindings.

```js
import { FileTree } from './tree.js'

const slots = 20
const tree = new FileTree({
  rowHeight: 24,
  onChange: paint,
  onOpen: row => openFile(row.id),
  onExpand: async (row, expanded) => {
    await setDirectoryExpanded(row.id, expanded)
    tree.setRows(visibleRows())
  },
})
function paint() {
  const rows = tree.render(slots)
  for (let slot = 0; slot < slots; slot++) {
    paintSlot(slot, rows[slot] ?? null)
  }
}
tree.setRows(visibleRows())
```

Supply an array in display order, with each expanded directory followed by its visible descendants. Use stable unique string IDs, even for files with identical labels in different directories. Replace snapshots after changes. Keep collapsed descendants out of the array.

```js
tree.setRows([
  { id: 'src', label: 'src', depth: 0, directory: true, expanded: true },
  { id: 'src/main', label: 'main.ts', depth: 1, directory: false, expanded: false },
])
```

- `render(count)` returns up to that many rows, each with `selected`. Hide unused slots, including their hit targets. Pass labels as text and use depth for indentation. Call again when resizing.
- `activate(slot)` takes a zero-based visible slot. It selects the row, then requests a directory toggle or opens a file. The host supplies an updated snapshot after expansion.
- `key(key)` accepts ArrowUp, ArrowDown, Home, End, PageUp, PageDown, ArrowLeft, ArrowRight, Enter and a space. Left closes or selects a parent. Right expands or selects the first child. Route these keys only while the tree has focus. Return unhandled keys to the host.
- `select(id)` reveals a row without activation. `selectedId` is null when nothing is selected. After collapse the nearest surviving ancestor takes the selection.
- `scroll(deltaPixels)` takes signed logical pixels. Positive values move down. Fractional deltas accumulate until a full row can move. It returns true when the visible range changes. Scrolling leaves selection unchanged.

Updating a snapshot indexes IDs and parents in linear time. Keyboard navigation, scrolling and slot activation use those indexes. Rendering copies only the visible range. Keep the same model between frames. Loading directories, handling stale asynchronous results and publishing accessible names, focus and expansion states remain the host's responsibility.

## Use the list alone

`new VirtualList({ rowHeight, onChange })` accepts arbitrary arrays via `setRows`. Its `render(count)` returns the visible slice. Use `reveal(index)` with an absolute row index and `scroll(deltaPixels)` with a wheel or touch delta. `offset` and `maxOffset` are measured in rows. This controller assumes a fixed row height and whole-row movement.

## Retained controls

The built-in `file-tree` and `virtual-list` elements manage their own visible rows.
Provide one `key<TAB>label` per line through a bound `rows` value. For a tree,
leading tabs indent children. Only the host supplies directory contents. `row-height`
sets the height in logical pixels, including row padding and borders. A selection
sets the control's `value` to the stable row key.

For a template mounted using `mountUI`, a `change`, `contextmenu` or `drop`
action receives a snapshot of the row event. With a custom synchronous
`dispatch(id, ui)` callback, call `treeEvent(ui)` from `tree.js` inside
dispatch. It returns `null` outside these events, for private controls,
or when an older engine lacks the optional extension.

- `value` is the selected, right-clicked or destination key. `detail`
  is 1 for activation and 0 for keyboard selection on `change`.
- `dragKey` is the source key on a file tree drop. An empty `value`
  denotes the background. Check `externalDrop` first when `external-drop`
  is enabled. The host validates outside destinations.
- `x` and `y` are logical window coordinates. `mods` uses shift,
  control, alt and meta bits 1, 2, 4 and 8. `button` retains its usual meaning.

Zig patch hosts can read `inputForEvent(...).?.tree` when present.
The Zig strings are borrowed during dispatch. The browser helper copies them.

Run `node --test tree.test.mjs` for the JavaScript controllers and
`node tree-wasm.test.mjs /path/to/ui.wasm` for compiled controls,
retained updates, raster output and the public `fileTreeView` adapter.
The latter uses the bundled font and defaults to the local UI Core build.

## Secondary actions

Pass `icon(row)` to return an image key or PNG data URL. The row reserves a
16 × 16 icon slot and separates the disclosure arrow, indentation, and text.
The button retains the original accessible name and owns all pointer events.
For filtered subtrees, `indentDepth(row)` can adjust visual indentation
without changing parent relationships or keyboard navigation.

In native Zig, call `ui.virtual_lists.setIcons(treeId, .{ .context = ctx,
.resolve = resolveIcon })` on the mounted UI while holding the UI lock.
The resolver receives the context, row label, folder flag and expanded flag.
Return a trusted image key from the resolver. Keep the context alive for
the duration of the binding.

Pass `onAction(row)` to `fileTreeView` to enable an additional button for
rows with an `actionLabel`. Clicking this button leaves selection and
expansion unchanged. Other rows use the full width. The label is bound as
text. Pending clicks on recycled slots are ignored.

Pass `onContext(row)` to `fileTreeView` to open a custom menu for the
painted row. Right-clicking a row leaves selection and expansion unchanged.
The surface suppresses the browser menu only where a handler runs.

On a native `<file-tree>`, use `oncontextmenu={menu}`. The event's
`data` contains the row key. Ignore empty data when the click hits
the tree background.

## Dragging between rows

Pass `onDrop` to opt in, and connect the view's pointer handler to
`mountUI`. Call `files.render(surface, height)` whenever the viewport
or tree changes, including the `onChange` callback used for edge scrolling.

```js
const files = fileTreeView('files', {
  onChange: requestTreeRender,
  canDrag: row => !row.protected,
  canDrop: (source, target) => target.directory,
  onDrop: (source, target, { copy }) => transfer(source, target, copy),
})
// In the mountUI options
// pointer: files.pointer
// When removing the view
// files.dispose()
```

Both predicates are optional and synchronous. The drop target is the
actual row under the pointer. The host decides where to put a file
dropped on another file. The host must check permissions, prevent
recursive copies and handle failures. Ctrl or Alt requests a copy.
On macOS use Option because Control-click can open the context menu.

A drag starts after five logical pixels of movement. Holding near the
viewport edges scrolls the tree. Dropping on the same row, an action
button or empty space cancels the drag. A refresh that replaces the
source row object also cancels the drop.

For the native `<file-tree ondrop={handler}>` contract, see the
[UI core guide](../../../ui-core/README.md).

When using row actions, supply an optional `actionGlyph` to display a short
symbol while retaining the full `actionLabel` for assistive technology.
For a second action supply `onSecondary(row)` and set `secondaryLabel` and
`secondaryIcon` on rows that provide this action. The host can style the
button using `.file-secondary`. Both handlers ignore stale slots if the
underlying entry changed between rendering and activation.
