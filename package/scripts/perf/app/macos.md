# Metal presentation intervals in Spark

Run the [instrumented input or editor benchmark](README.md#metal-timing-during-input)
with `--metal-timing`. Each measured launch includes
`samples[].evidence.metalPacing` for the complete trace captured through
the callback drain, including startup and redraws between inputs.

- `presentation` counts shown, skipped (the system returned zero), missing
  and invalid presentation timestamps. `missingFrameIds` counts unobserved
  frame numbers between two recorded frames in the same presenter.
- `missingCompletions` and `failedCompletions` describe command buffer
  callbacks separately. A presentation callback can arrive independently.
- `present_interval_ms` measures elapsed time between displayed drawables.
  A known skip extends that interval. Missing frame numbers, missing
  callbacks and invalid presentation times break it. Check `samples`
  before comparing `p50`, `p95` or `max`. The latter three fields are
  absent when there are no usable intervals.

## First command buffer

Read `samples[].evidence.metalPacing.firstCommand` to inspect frame 1
of each new presenter, even when it predates the first input. The first
command can also fall inside an input interval. The two series may overlap.
The harness never substitutes a later frame when callbacks arrive late
or frame 1 is missing. `status` is `missing` without a completion,
`invalid` for failed work or inconsistent CPU timestamps, and `observed`
for a completed buffer with ordered CPU markers.

An observed command records `drawable_wait_ms` and `encode_ms`. Valid GPU
timestamps add `submit_to_gpu_start_ms`, `gpu_ms` and
`acquire_to_gpu_end_ms`. That last duration begins just before drawable
acquisition. It excludes process startup, earlier layout work and the wait
for display. A valid presentation callback adds `submit_to_present_ms`
as separate evidence. Only CPU and GPU phases enter the first-command
comparisons. Missing values exclude the corresponding pairs. Repeated
process launches can share system caches.

## Whole-launch pacing

The driver pauses 33 ms after each reply. Long intervals can include that
pause or a period with no redraw. Use these figures to compare the same
workload and display setup. The separate `inputFrames` series associates
frames with input by time, and guest acknowledgement measures a title
change. Presentation intervals stay outside the paired latency thresholds.
