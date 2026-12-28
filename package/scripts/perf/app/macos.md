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

The driver pauses 33 ms after each reply. Long intervals can include that
pause or a period with no redraw. Use these figures to compare the same
workload and display setup. The separate `inputFrames` series associates
frames with input by time, and guest acknowledgement measures a title
change. Presentation intervals stay outside the paired latency thresholds.
