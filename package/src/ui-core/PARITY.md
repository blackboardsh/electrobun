# GPU UI comparisons and acceptance tests

Electrobun's shared Zig engine already handles flex growth and shrinkage, wrapping, gaps, baseline alignment, CSS grid, reactive templates, text shaping and a semantic tree. Compare user-visible behavior across desktop, Spark OS and mobile. Sharing the layout code alone cannot establish that every host forwards the same input and accessibility information.

## Responsive layout

[Zed GPUI's style API](https://docs.rs/gpui/latest/gpui/struct.Style.html) includes aspect ratio, padding, gaps and size constraints. [Yoga's sizing rules](https://www.yogalayout.dev/docs/styling/aspect-ratio) allow a ratio to override a cross dimension. Electrobun authors write CSS, so the expected behavior here follows [CSS aspect-ratio](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/aspect-ratio). Two definite axes take priority. The selected box model determines whether padding and borders count toward the ratio.

For example, this keeps a responsive preview next to the square action area even as its parent changes width.

```html
<section style="display:flex;align-items:start;gap:12px">
  <div style="flex:1;aspect-ratio:16/9"></div>
  <button style="height:44px;aspect-ratio:1" aria-label="Add">+</button>
</section>
```

The regression fixture in [layout.zig](src/layout.zig) uses the same geometry measured in Chromium and WebKit at 400 × 500 CSS pixels. It covers ratio transfer from height, flex allocation, stretch, content-box padding, grid, positioned boxes and automatic block width. The initial containing block stays viewport-sized when the document is taller. A transformed ancestor also supplies the containing block for absolute descendants.

Run `zig build test -Dtest-filter=layout.test` in this directory. For a new case, compare border rectangles using `getBoundingClientRect()` on the same markup at the same viewport. Where the engines disagree, record the chosen behavior in the fixture. Remaining cases include intrinsic minimum sizes for overflowing text, replaced content, nested percentage grids and fixed descendants of transformed containers.

## Compare native and browser components

The [panels fixture](testdata/components/panels.json) drives one editor and a read-only terminal beside a file list. It checks focus, selection, Unicode paste, backspace, terminal output and reflow at 1×, 1.25× and 2×. Both hosts use the same embedded font and check field values and bounds at each step.

Run this from `package/src/ui-core` with Zig and Node on PATH. Use a fresh absolute path for each run. The native test creates the frames directory and fails if it already exists.

```sh
work="$(mktemp -d)"
export ELECTROBUN_UI_SNAPSHOTS="$work/frames"
export SPARK_UI_OUT="$work/engine"
export SPARK_BROWSER_OUT="$SPARK_UI_OUT"
zig build test -Dtest-filter='component parity'
ZIG=zig sh build-browser.sh
node --test ../browser/gpu-ui/components/panels.test.mjs
```

The [native test](src/component_parity_test.zig) paints complete CPU frames. The [WebAssembly test](../browser/gpu-ui/components/panels.test.mjs) keeps the previous pixels and compares its incremental updates byte for byte. Both tests also run independently when the snapshot variable is unset. For a mismatch, first compare the state and bounds at the earliest failing step. A stale rectangle with correct bounds usually points to invalidation or clipping.

The checks cover the portable CPU renderer. Run the same interactions on the native window and browser canvas to check platform fonts, physical input and GPU presentation.

## Next priorities

1. **Keyboard and assistive technology.** Use the [WAI keyboard patterns](https://www.w3.org/WAI/ARIA/apg/practices/keyboard-interface/) to test a dialog containing a tab set and a list. Verify logical Tab order, visible focus, arrow navigation within groups, restoration after dismissal and scrolling to focus. Inspect [the semantic tree](src/a11y.zig) after every change. Then test the same app with VoiceOver and Narrator. For Linux, evaluate the existing tree against AT-SPI or [AccessKit](https://accesskit.dev/). For the canvas hosts, verify that screen readers can perceive and activate each control, including after rotation. Keep host checks separate from unit tests.
2. **Large lists.** [GPUI uniform_list](https://docs.rs/gpui/latest/gpui/fn.uniform_list.html) lazily renders equal-height items. [egui ScrollArea](https://docs.rs/egui/latest/egui/containers/scroll_area/struct.ScrollArea.html#method.show_rows) provides a row-range API. Add a visible-range primitive alongside keyed template iteration. In a 100,000-row example, verify bounded live node counts, keyboard jumps to the ends, correct row indexes for assistive technology, and preserved selection after insertion above the viewport.
3. **Scrolling and overlays.** Exercise sticky headers, transformed ancestors, clipping, wheel propagation and hit testing in a nested list. Compare painted bounds, pointer targets and reported accessible bounds at two display scales. Verify overlay dismissal with Escape and touch outside the overlay.
4. **Text editing.** Exercise composition, selection, emoji, bidirectional navigation, clipboard and undo in each host. Include software keyboard resizing on a phone. Start with editable text inside a scrolling panel to catch clipped caret and focus regressions.

## Host checks

The browser and packaged mobile renderer expose the shared semantics tree alongside GPU surfaces. The browser uses standard roles and ARIA states. Controls can forward assistive actions to the engine. The matching WASM renderer is required. Rebuild the browser kit after changing UI core. Staging a mobile SDK with an older prebuilt kit can leave the canvas without accessible controls.

From the Electrobun checkout with Zig on PATH, the browser dependencies installed and Playwright configured with Chromium and WebKit, run

```sh
export ZIG="$(command -v zig)"
package/src/ui-core/build-browser.sh
node package/src/browser/hop/build.mjs
(cd package/src/browser/hop && node test-accessibility.mjs)
```

If Playwright lives outside the browser package, set `MOBILE_PLAYWRIGHT` to its absolute package directory. These tests inspect Chromium's accessibility tree and interact with rendered controls in both engines. Actual VoiceOver, TalkBack, NVDA and Orca sessions are still needed.
