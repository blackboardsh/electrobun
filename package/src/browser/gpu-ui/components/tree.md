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

Run `node --test tree.test.mjs` from this directory.

## Secondary actions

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
