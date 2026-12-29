# Headless GPU UI benchmark

From `package`, run `node scripts/perf/ui/bench.mjs --samples 60 > ui.json`.
Use `--zig /path/to/zig`, `ZIG_BINARY`, `ZIG` or the vendored Zig 0.17.1. macOS
needs the Xcode SDK. Linux and Windows use the portable text backend. On
macOS set `ELECTROBUN_UI_PORTABLE_TEXT=1` to measure that path separately.
Keep system fonts, OS, display scale scenarios, toolchain and hardware fixed
for comparisons. Run on an otherwise idle machine. Use `--samples 3` for a
quick correctness check and `node --test scripts/perf/ui/summary.test.mjs`
to check reporting without compiling Zig.

Each case discards nine warmups and records the requested number of frames.
The ReleaseFast binary exercises UI core directly without a desktop session.

- Badge and panel cases change a background color on the same dashboard at
  1280×720 and 2560×1440. Each updated display list is rasterized three ways.
  Fresh measures allocation, full CPU rendering and teardown. Retained full
  reuses the renderer and buffer. Damage replays the affected regions using
  the retained renderer and damage cache. Measurement order rotates on each
  frame. The benchmark checks all three outputs for exact pixel equality.
- Typing inserts characters at the midpoint of a 2,000-line code editor.
  Scroll moves by four lines in alternating directions. Resize alternates
  between 1080 and 1280 logical pixels wide. Each uses its own document.
  Update measures the synchronous action through display list production.
  CPU frame includes that interval plus retained raster and any buffer resize.
  An additional full render verifies pixels outside the timed interval.

JSON contains medians, nearest-rank p95s, ordered raw samples and counts of
CPU frames over 60 Hz and 120 Hz time budgets. The counts indicate CPU work
that exceeds the corresponding frame interval. Actual display pacing,
OS event delivery, guest code, GPU uploads, GPU execution and presentation
require a separate native application measurement. Pixel mismatches, failed
actions, malformed results and missing samples make the command fail.
