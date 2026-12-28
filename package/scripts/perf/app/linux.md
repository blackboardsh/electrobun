# Linux Spark app benchmarks on Xvfb

Run from `package/` on Linux with Node 24, Python 3.9+ and a trusted native
devkit matching the machine. Set `ZIG` to the matching compiler for releaseFast
if the vendored binary is absent. Install `python-xlib==0.33` for that Python
interpreter (or the distribution's `python3-xlib`), Xvfb and xauth. On Ubuntu
24.04 the runtime dependencies include GTK 3, WebKitGTK 4.1, Ayatana AppIndicator,
PipeWire, librsvg, Mesa and fonts.

```sh
python3 -B scripts/perf/app/test_linux.py
node scripts/perf/run.mjs --suite app --devkit dist --samples 4 --idle-seconds 60 > idle.json
node scripts/perf/run.mjs --suite app --devkit dist --input --samples 4 > button.json
node scripts/perf/run.mjs --suite app --devkit dist --editor --cpu --samples 4 > editor.json
```

Both guest formats run by default. The shared [comparison options](README.md#interleaved-comparison)
also apply. Each invocation creates a private 1600×1000 Xvfb display with a
fresh authority cookie and temporary app home. The harness needs no external
window manager or display. It verifies the launched Spark child's executable,
parent, process group, session and start time. The launcher, Xvfb and other
processes are excluded from the resource measurements.

- `spawn_ms`, `mount_ms` and `bitmap_submit_ms` time receipt of the launcher
  PID, guest mount and first successful CPU bitmap submission markers. The
  harness sets `LIBGL_ALWAYS_SOFTWARE=1` and requires the `Thunder CPU UI`
  marker even under `auto`. Automatic launches also set
  `VK_DRIVER_FILES=/nonexistent` in the child environment. Older kits can
  otherwise present through software Vulkan on Xvfb without reporting a
  bitmap submission. This measures automatic fallback with no Vulkan driver
  available. Compare samples with matching `evidence.vkDriverFiles` values.
  The `--cpu` path forces software directly and leaves driver selection alone.
- Idle sampling starts after 1.5 seconds of settling. `cpu_percent` uses
  the kernel process CPU clock relative to elapsed time, where 100% equals
  one logical core. `rss_bytes` and `pss_bytes` come from Linux
  `/proc/<pid>/smaps_rollup` at the end of the interval. Context switch
  rates count voluntary and involuntary switches of threads present at both
  snapshots, matched by thread ID and start time. Joined and departed thread
  counts are in the sample evidence. A context switch is distinct from a
  timer wakeup.
- Input requires a unique mapped Spark input layer under the GTK window
  whose `_NET_WM_PID` matches the verified child. The harness sends X11
  events directly to that layer, with propagation disabled. It never
  moves the pointer or sends global keyboard shortcuts. `--editor` uses
  Ctrl+Home and 1,000 Down events before the first x. The [guest](editor/main.ts)
  checks document length, insertion point and characters.
- First acknowledgement includes startup, X11 window discovery and any
  caret positioning. The next 20 dispatch-to-title observations include
  X11 delivery, guest handling and the title round trip. They use the same
  report fields as the macOS button and editor probes but different input
  mechanisms. Compare within a platform. These are neither hardware GPU
  timings nor measurements of when an edit became visible.
