# App performance

Use the [packaged Bun and WebKitGTK comparison](webview/README.md) for
Linux system WebView startup, real clicks through native RPC, and idle
CPU, memory and context switches. It runs independently of the Spark
Studio measurements below.

## Windows Zig build experiment

With native MSVC configured, Hutch on PATH and the pinned Windows Zig in
`package/vendors/zig`, run this from the repository root.

```powershell
python -B package/scripts/perf/windows/zig_build.py --pairs 2 --output zig-build.json
```

To run the same diagnostic on GitHub Actions, dispatch `performance.yml`
with `windows_zig=arm64` or `windows_zig=x64` and `zig_pairs=2`. This selects
only the experiment. The downloaded artifact contains `zig-build.json`.
Both Windows diagnostics use GitHub-hosted runners. The x64 release build
uses Namespace, so its hardware can differ.

Native Windows release builds in GitHub Actions run at most two of these
four Zig projects at once and wait before bundling JS. Developer builds,
debug builds and cross-target Windows builds retain synchronous invocation.

Each pair compares the synchronous runner with two asynchronous
project slots. The second pair reverses order. Each mode gets a fresh Zig
cache and an immediate repeat using the same caches and empty install
directories. Cold refers to Zig caches. The OS file cache stays warm.
Both modes run the release commands for extractor, Core, UI and launcher
with Zig's default internal parallelism. The probe leaves `dist` and the
regular project install directories untouched.

Wall time covers only the four Zig builds. A negative `twoMinusOneMs`
means two slots finished sooner. Each Windows job includes the bootstrap,
Hutch, Bun and compiler descendants through output verification. The
100 ms samples sum simultaneous resident working sets, so they can miss
brief peaks and count shared pages more than once. The job's peak
committed bytes are a separate kernel counter. Compare all six PE hashes,
per-project overlap, memory and paired cold and warm times. A difference
between serial runs also needs investigating. Each file records the COFF
timestamp, checksum, header digest and raw section digests alongside the
full SHA-256. Matching code sections alone cannot establish byte identity.
This diagnostic measures the Zig phase of a release build.

## Runtime measurements

Run from package with Node 24 and Zig 0.17. Use a matching, trusted devkit for
the graphical tests. Keep those windows visible and run one suite at a time.

```sh
hutch test:perf --suite ui --samples 60
hutch test:perf --suite scene --samples 60
hutch test:perf --suite bindings --samples 10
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
with the polling scheduler. Use Node 24, Xcode command line tools and Zig 0.17.1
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

## Spark binding updates

From `package`, run `node scripts/perf/run.mjs --suite bindings --samples 10`.
Both ReleaseSmall and ReleaseFast alternate which decoder runs first per pair.
Each side starts with a fresh reactive scope, warms up for 1,024 batches and
times 100,000 batches of ten Studio binding updates. Each batch decodes ten
names and three short strings from simulated guest memory. Two values change.
The benchmark checks reactive versions and final values after timing.

Raw pairs contain total elapsed nanoseconds. Metrics report median nanoseconds
per ten-update batch and the median within-pair ratio of temporary to owned
time. A ratio below one favors temporary storage. This measures decoding,
cleanup and reactive state updates. Guest execution, the host call boundary,
layout, rendering and presentation are outside the timed region.
