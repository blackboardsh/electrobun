# App performance

Run from package with Node 24 and Zig 0.17. Use a matching, trusted devkit for
the graphical tests. Keep those windows visible and run one suite at a time.

```sh
hutch test:perf --suite ui --samples 60
hutch test:perf --suite scene --samples 60
hutch test:perf --suite app --devkit dist --samples 5 --idle-seconds 10
hutch test:perf --suite app --devkit dist --samples 5 --cpu
hutch test:perf --suite app --devkit dist --baseline-devkit ../baseline --order abba --samples 8
hutch test:perf --suite app --devkit dist --input --samples 5
hutch test:perf --suite app --devkit dist --editor --samples 6
hutch test:perf --suite app --devkit dist --editor --metal-timing --samples 6
hutch test:perf --suite ipc --devkit dist --samples 30
```

The equivalent direct entrypoint is `node scripts/perf/run.mjs`. With
`--editor` or `--input`, [Metal timing](app/README.md#metal-timing-during-input)
reports submission, GPU execution and available presentation timestamps
separately from guest acknowledgement.

The [scene suite](scene/README.md) checks the Linux and Windows Spark CPU
overlay compositor against reference pixels with simulated scene readback.
The [UI suite](ui/README.md)
checks pixel parity and times layout, large editor interactions and CPU frame
preparation. [Studio](app/README.md) measures both guest formats on macOS.
[IPC](ipc/README.md) exercises a real WebView. The DOM acknowledgment and next
animation callback are input-response proxies. Measure physical input and scanout
externally. For Spark host counters enable HOP_UI_PROFILE=1. The macOS app suite with
`--input` uses a separate instrumented button app to measure AppKit event
dispatch through a guest response observed in the window title.
Use `--editor` for verified insertions halfway through 2,000 lines of code.
These acknowledgements can arrive before rendering finishes.

For Metal timing, run a single macOS Spark UI process with
`HOP_UI_METAL_TIMING=1` and redirect stderr to metal.log. Run
`python3 scripts/perf/app/metal.py <metal.log` for per-frame GPU execution,
encoding and available presentation times. Zero presentation timestamps
are excluded. Submission time alone cannot establish GPU execution time.

Save stdout as JSON. Paired app runs keep both sets of raw samples and binary
digests together. Use [paired history](app/README.md#paired-history) with
`--baseline-devkit /path/to/control --paired-history pairs.jsonl --runner mac1-2x-60hz-ac`
to track reversed-order comparisons and calibrate advisories from same-build runs.
Use a separate file for single-build runs. Add `--history /path/to/history.jsonl --runner mac1-2x-ac`
to append metrics and compare against up to 12 prior invocations with the same
settings. Choose a separate runner label for each display, backend and power
configuration. Use a consistent devkit location and record the exact binary
revision alongside the results. The revision in the output identifies the harness
checkout. Start new history after changing the workload. After five observations,
an advisory flags a worsening bigger than both 10% and four robust standard
deviations estimated from median absolute deviation. Inspect raw samples and
repeat interleaved runs before concluding a regression. Never gate releases
from noisy timing data alone.

The performance workflow on main saves UI history in a separate Actions cache
and uploads the full report as an artifact twice weekly. Cache eviction restarts
the comparison window. A new CPU model or kernel may also start a fresh series.
Increment the history key version when changing a workload. Alerts in the run
summary are advisory and never skip validation.

## Spark RPC timeout scheduler on macOS

From `package`, compare working sources against a trusted local Git revision
with the polling scheduler. Use Node 24, Xcode command line tools and Zig 0.17.0
in `vendors/zig/zig` or pass `--zig /path/to/zig`.

```sh
node scripts/perf/rpc/bench.mjs --baseline v2.0.9-beta.58 --samples 5 > rpc.json
node --test scripts/perf/rpc/*.test.mjs
```

Both sides use the current Zig SDK and one harness in private temporary copies.
It drives Spark command 27 and actual macOS timers with simulated page replies.
Bursts register and cancel 64,000 requests in groups of 1 or 32 and include
queued maintenance. Rapid runs request a 1 ms reply across 500 rounds at each
width. Other cases cover a 1 s reply and two silent views with one removed
before the 5 s timeout. The default five samples per case alternate run order.
Compare both sides’ source hashes, raw samples and medians. CPU and wall times
are nanoseconds. OS interrupt wakeups and timer callbacks are separate counters.
This isolates scheduler cost. Use the IPC suite for end-to-end WebView latency.
