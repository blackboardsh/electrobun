# Spark scene composition

This CPU benchmark drives the Linux and Windows programmable-overlay implementation
in `pass_presenter.h` without a window, driver, VM, SDK installation or network
dependency. It can run on macOS as a portability check. macOS applications use
a different Metal presenter. This fixture covers neither Metal nor standalone
UI windows.

Use Node 24 and Zig 0.17 from `package/`. The default count is 12 per case.
Use more samples to interpret the tail.

```sh
node --test scripts/perf/scene/summary.test.mjs scripts/perf/run.test.mjs
node scripts/perf/run.mjs --suite scene --samples 60 > scene.json
```

Use `--zig /absolute/path/to/zig` to override the vendored compiler. The harness
builds the same C++17 header path with the Spark runner's size optimization
and no C++ runtime. Four warmup frames follow initial seeding. Setup, source
rasterization, reference calculation, validation and reporting are untimed.

| Workload | Frame behavior |
|---|---|
| idle | Paused scene, unchanged overlay, no submission |
| caret | Paused scene, blinking 2×18 caret over a text panel |
| scroll | Paused scene, bitmap text displaced by seven pixels |
| full | Paused scene, full translucent overlay and text changing |
| animation | Moving triangle under an unchanged text panel |
| scaled | Moving 2048×1152 scene under a 2560×1440 overlay |

Other cases use a 1280×720 target and scene. The fixture uses Thunder's
software triangle rasterizer to prepare two deterministic scene inputs.
The premultiplied RGBA overlays contain fixed bitmap numerals. The separate
[UI suite](../ui/README.md) exercises actual text layout and rasterization.
Each submitted image must match an independent pixel reference, including
nearest-neighbor scaling and alpha rounding. The untimed preflight also
checks odd dimensions, the first frame without a scene, pause, resize,
teardown and reattachment. For revisions with retained submission, the sink
also rejects frames to check that a clean tick retries the same pixels once,
new content supersedes a pending retry, and repeated present commands reuse
the composite until output or UI damage changes it.

- `update_ms` covers overlay ingestion. `composite_ms` covers the native frame
  callback through a sink that borrows the output buffer. `cpu_ms` sums both.
  These measure elapsed CPU-side time, including scheduler interruptions.
  Idle measures the cost of a callback if invoked, not the callback rate.
- `initialAllocations` and `initialBytes` describe initial overlay storage.
  Per-frame allocation samples count direct `malloc` calls in the compositor.
  All tracked allocations must be freed on close. These counters exclude scene
  data, reference buffers, drivers and other process allocations.
- `changedUiPixels` describes the actual differences between the two overlay
  inputs. `uiInputBytes` records the bytes copied into the retained overlay.
  The fixture passes a 2×18 caret or the 300×720 scroll panel when the
  presenter supports damage rectangles. Older revisions copy the whole UI.
  `sinkBytes` stays at a complete RGBA frame for every submission. Neither
  counter measures memory-bus traffic or the cost of the final GPU upload.
- `simulatedReadbacks` and `simulatedReadbackBytes` count fresh packed scene
  inputs offered by the mock pass renderer. Vulkan staging, D3D row pitch,
  synchronization, GPU execution, uploads and display latency require separate
  instrumented device runs. No GPU or presentation timings are reported.

## Compare revisions

The manual Spark host workflow accepts a full `scene_baseline` commit SHA.
It runs the same fixture against both checkouts in ABBA order on Linux x64
and Windows x64 and ARM64. Each report includes its measured source revision.

Keep the harness, compiler, sample count, host and power settings fixed.
From `package/`, point `--scene-source` at the **repository root** of a
second trusted checkout, for example a detached worktree at the baseline
commit. It must expose the same overlay entry points and state contract.

```sh
node scripts/perf/run.mjs --suite scene --samples 60 --scene-source /path/to/baseline > base-1.json
node scripts/perf/run.mjs --suite scene --samples 60 > candidate-1.json
node scripts/perf/run.mjs --suite scene --samples 60 > candidate-2.json
node scripts/perf/run.mjs --suite scene --samples 60 --scene-source /path/to/baseline > base-2.json
```

Check that `workloadSha256`, dimensions and per-case input counts agree.
`revision` identifies the harness checkout. `sourceRevision` and
`sourceSha256` identify the measured checkout and included headers.
Compare per-case medians and p95 across repeated runs. Use the common
`--history` and `--runner` options for repeated single-build tracking.
