# Spark desktop performance

The CLI selects a host runner for the current platform. See
[Linux on private Xvfb](linux.md) or [Windows instructions](windows.md)
for setup and platform-specific measurements.

## macOS

Run from `package/` in a logged-in macOS desktop session. Use Python 3.9+,
Node 24 and a trusted devkit matching the host architecture. For releaseFast,
set `ZIG` to the devkit's Zig compiler version (the vendored binary is detected
if present). By default the tool uses `HUTCH_ELECTROBUN_DEVKIT_ROOT` or `dist/`.

```sh
python3 -B scripts/perf/app/test_studio.py
python3 scripts/perf/app/studio.py --devkit /absolute/path/to/devkit --samples 5 --idle-seconds 5 > studio.json
python3 scripts/perf/app/studio.py --cpu --mode releaseSmall --samples 10 --idle-seconds 0 > software.json
```

Each invocation compiles Component Studio from the repository template and
uses the selected devkit's Spark bundler to produce unpacked macOS development
apps. The benchmark opens temporary windows and terminates only its own
launcher groups. By default it excludes one warmup per mode, alternates launch order
and emits one JSON object on stdout with raw `samples` and flat median
`metrics` keyed by guest mode, requested renderer and measurement. Both
modes run by default. Compilation and bundle creation are outside launch timing.

- `spawn_ms`, `mount_ms` and forced software `bitmap_submit_ms` measure
  wall time from launcher invocation until receipt of the child PID,
  Hop ready and first successful software bitmap submission log markers.
  Mount can precede drawing. None measures input readiness, GPU execution
  or visibility on screen. `auto` allows fallback.
- After a 1.5 second settling period, the runner samples the Spark child
  with Darwin proc_pid_rusage. CPU is percentage of one logical core over
  the actual sampling interval. Interrupt wakeups are per second. RSS and
  physical footprint are distinct byte counts at the end of the interval.
  The launcher, WindowServer and other processes are excluded.
  Set `--idle-seconds 0` to skip these metrics.
- `bundle_bytes` sums regular file sizes, without compression.

Compare runs on the same machine, display configuration and revision of the
template, with no concurrent builds. Keep the windows unobscured and do not
interact. Record the devkit commit and hardware alongside the report. The
Core digest distinguishes rebuilds with the same version. For idle experiments,
sample at least 60 seconds and review the spread before drawing conclusions.

## Interleaved comparison

Use two compatible devkits on the same Mac. Point both paths at the same
devkit for an A/A noise check. All fixtures support paired runs.

```sh
python3 scripts/perf/app/studio.py --devkit /tmp/candidate --baseline-devkit /tmp/baseline \
  --mode releaseSmall --samples 4 --warmups 2 --idle-seconds 60 > paired.json
python3 scripts/perf/app/studio.py --devkit /tmp/candidate --baseline-devkit /tmp/baseline \
  --input --order shuffle --seed 27 --samples 10 > paired-input.json
```

The baseline Hop compiler produces one shared guest. Both bundlers receive
the same Wasm, HTML and CSS (digests in `workloadSha256`). Each kit runs its
own AOT compiler in releaseFast. Use separate single-kit runs to investigate
changes to the Hop compiler itself.

`--warmups` (at least one) and `--samples` count rounds. Each round launches
each mode once per kit, keeping the two kits adjacent for each mode. Warmups
skip idle sampling and are excluded from results. The default `--order abba`
starts with baseline then candidate and reverses the full sequence on the
following round. `--order shuffle` randomizes mode order and which kit goes
first per mode at the start of each two-round block (default seed 0), then
reverses the sequence. Use an even sample count for balanced ordering.

Top-level `metrics`, `samples`, `devkitVersion`, `coreSha256` and `binarySha256`
describe the candidate. The `baseline` object contains the same fields for
the baseline. Merge samples by zero-based `launchIndex` to inspect drift or
compare adjacent pairs. `pairedDeltas` summarizes candidate minus baseline for
adjacent launches of the same mode in the original units. Subtracting overall
medians can give the opposite sign.

`balancedDeltas` averages each two consecutive, opposite-order differences
for a mode. This cancels a constant drift per launch within each ABBA or BAAB
block. The report gives the median of the block averages, median absolute
deviation (MAD), counts above and below zero, and `reference`, the median of
the corresponding baseline averages. A block with an incomplete pair is
excluded for that metric. `missingPairs` counts incomplete pairs.
`unmatchedPairs` counts complete pairs left outside blocks, including an odd
last round. Inspect these counts and the raw samples for changes in coverage.

### Paired history

Run from `package/`. Record separate invocations on a quiet machine. For
example, collect five A/A runs with both paths pointing to the same build,
then test one candidate. Keep the full JSON reports alongside the history.

```sh
for n in 1 2 3 4 5; do
  node scripts/perf/run.mjs --suite app --input --samples 4 --order abba \
    --baseline-devkit /tmp/control --devkit /tmp/control --runner mac1-2x-60hz-ac \
    --paired-history pairs.jsonl > "control-$n.json" || break
done
node scripts/perf/run.mjs --suite app --input --samples 4 --order abba \
  --baseline-devkit /tmp/control --devkit /tmp/candidate --runner mac1-2x-60hz-ac \
  --paired-history pairs.jsonl > candidate.json
```

`--paired-history` appends compact records to a dedicated JSONL file.
Keep single-build `--history` in a different file. Label the machine, display,
scale, refresh rate and power configuration in `--runner`. Comparisons match
the OS, kernel, CPU, architecture, runner, suite, workload digests, modes,
requested renderer, Metal instrumentation, sampling settings and launch order
including shuffle seed. `auto` permits fallback. A fixed baseline version and
packaged binary digests identify the control independently of paths. Each
record also saves the candidate identity and harness revision. Only matching
versions **and** identical binaries on both sides count as A/A.

`pairedComparison` considers the last 12 distinct matching A/A invocations.
A metric needs five prior controls and a current run with at least two full
blocks each, with no missing pairs. At four rounds that requires 40 measured
control launches per mode across the five invocations, plus eight launches
for the comparison. Warmups are excluded. CPU, macOS interrupt wakeups and
Linux context switch rates each require `--idle-seconds 60` or longer.
Ineligible metrics show control counts without a threshold.

For each eligible metric, take the five or more A/A block medians. The
advisory threshold is the largest of the following values.

- The largest absolute A/A delta.
- The absolute median A/A delta plus 4 × 1.4826 × MAD of those deltas.
- 10% of the median A/A `reference`.
- One microsecond, one byte, one interrupt wakeup, one context switch
  or one millisecond of CPU time, converted to the reported units.

Only a candidate whose block median minus its own MAD exceeds the threshold
raises an advisory. Repeat the comparison and investigate raw samples before
concluding a regression. These checks are descriptive and never gate releases.

## First interaction and guest response

```sh
python3 scripts/perf/app/studio.py --devkit /absolute/path/to/devkit --input --samples 5 > input.json
```

The optional `spark-input` suite uses a separate single-button Spark fixture.
It needs macOS command line tools. It links a test driver into the temporary
bundle that re-exports its own copy of the stock wrapper, with a distinct
install name and ad hoc signature. It makes no changes to the devkit, posts
no system-wide input and requires no accessibility privileges.

Before dispatch, the driver checks that the button center hits the native
GPU UI input view. A resize can leave that view offscreen while the layer
is visible. In that case the driver runs the wrapper's pointer routing at
the simulated point, then checks the target again. This preparation precedes
the dispatch timer. The driver sends one matching mouse-down and mouse-up
pair directly to the fixture NSWindow without moving the system pointer.
The real GPU UI listener runs the guest's press handler, changes its reactive
label and sets the window title to a new sequence number. The driver checks
that title on the next main queue turn. If the previous title remains during
a steady input, the driver checks again at 1 ms intervals for up to one second.
It measures the entire delay without resending the input. Missing or reordered
replies fail.

- `first_interactive_ms` is an upper bound from launch until the first
  successful click acknowledgement reaches the harness. It includes driver
  loading, startup retries (10 ms nominal spacing), and log delivery.
- `input_p50_ms` and `input_p95_ms` measure dispatch to observed title
  change on the main thread for the next 20 clicks per launch, separated
  by at least 33 ms. Each row includes individual times under `inputMs`.
  The report aggregates those per-launch statistics by median.
- These metrics exclude physical input and screen presentation latency.
  `--cpu` also requires the initial bitmap submission marker. No idle
  or bundle size measurements are made in this instrumented fixture.

For a macOS regression check, run
`STUDIO_MAC_ROUTING_KIT=/absolute/path/to/devkit python3 -B scripts/perf/app/test_mac_input.py`.
It opens one temporary releaseSmall software fixture and deliberately parks
the input view before click 18. It requires the parked state and all 21
acknowledgements. This check produces no benchmark report.

### Bundle size attribution

Add `--size-breakdown` to an app run on macOS with Xcode Command Line Tools.
After all timed launches, `bundleSizes` lists per-file sizes and totals by
mode for each kit. The runner uses `strip -S -x` on scratch copies of Mach-O
binaries in Contents/MacOS and compresses each file separately with gzip
level 6. Resources count unchanged in the stripped total. Use this estimate
to identify which components grew. It excludes archive metadata and any
subsequent signing changes. The measured apps stay intact.

### Linux release symbols

Linux releases save both native wrappers, the extractor and the headless
installer before removing symbol or debug data. Download the
`linux-runtime-symbols-<arch>-<attempt>` Actions artifact while the workflow
artifacts are retained. Its `manifest.json` pairs the SHA-256 of each
published file with the SHA-256 of the corresponding original. For an
installer, compare against the original kit stub before the app payload
was appended. Use the matching unstripped file with a debugger.

Staging compares ELF program headers, allocated sections and notes,
including dynamic symbols, unwind tables and build IDs. The release then
runs the normal ABI checks and desktop and installer tests on staged files.
Local builds keep the original files unless `ELECTROBUN_LINUX_SYMBOLS_DIR`
points to a new directory outside the kit.

### macOS release symbols

The release job saves original copies of Core, the native wrapper, hop
and hop-ui in the `macos-runtime-symbols-<arch>-<attempt>` Actions artifact.
Download the originals during the workflow's artifact retention period if
you need long-term crash symbolication. Check the binary UUID in the crash
report against `xcrun dwarfdump --uuid` on the original before using
`atos -o <original> -l <load-address> <program-counter>`. The Spark executable
in an app may be a renamed hop or hop-ui. The optimizer leaves both fast
runners unchanged. Original files retain local symbols that the compiler
emitted. They do not add source line information absent from the build.

The release step removes local symbols from first-party linker-signed
binaries with matching identifiers and from unsigned, single-architecture
Intel binaries. It checks the UUID, signing state and exported addresses
before replacing a file. App signing still happens during packaging.

## Large code editor

```sh
node scripts/perf/run.mjs --suite app --editor --devkit /tmp/candidate \
  --baseline-devkit /tmp/baseline --samples 6 --order abba > editor.json
HUTCH_ELECTROBUN_DEVKIT_ROOT=/tmp/baseline python3 -B scripts/perf/app/test_studio.py
```

The optional `spark-editor` fixture uses the same test-only wrapper technique
as `--input`. Choose one fixture per invocation. The unwrapped
`data-code-editor` has a 640 px viewport, 18 px line height and the same
2,000 numbered lines as the [UI benchmark](../ui/README.md). Setting the
devkit variable for the tests enables a headless check of the compiled
guest against correct, missing and misplaced edits.

The driver calls AppKit's `insertText:replacementRange:` on the fixture
window's first responder. The initial insertion uses a zero-length range
before `const entry_1000`. Each of 20 subsequent insertions uses the live
caret, with at least 33 ms between attempts. The guest's input handler
copies the document into a reusable buffer via `hop.readValue`, verifies
its length, the growing run of x characters and surrounding context,
then acknowledges each edit through the window title. A mismatch fails
the run. The driver never posts global input or uses the clipboard.

- `first_edit_ack_ms` measures launch through receipt of the first verified
  edit marker. It includes window creation, mounting and the initial edit.
- `edit_ack_p50_ms` and `edit_ack_p95_ms` measure AppKit text dispatch
  through observation of the updated title on the main queue, including
  guest verification and the full document copy. Each launch records
  the 20 individual durations in `editAckMs`.
- The acknowledgement can precede layout and painting. These timings
  exclude physical keystroke delivery and do not establish when the edit
  reached the screen. Use the UI benchmark to check update and CPU raster
  costs. Even with `--cpu`, the initial bitmap marker only confirms startup
  submission and cannot identify a frame containing a particular edit.

### AppKit editor timing

On macOS, use the guest-verified `edit_ack_*` timings for the total.
The CPU and automatic renderer runs also split each verified edit at
the return from `insertText:replacementRange:`. The driver reads the same
clock once at that point and writes both measurements after it observes
the expected title.

- `edit_insert_text_p50_ms` and `edit_insert_text_p95_ms` cover the
  synchronous AppKit call, including work performed before it returns.
- `edit_post_insert_ack_p50_ms` and `edit_post_insert_ack_p95_ms` cover
  the remaining time through acknowledgement. This includes main queue
  scheduling, the guest's response, the NSWindow title change and
  observation of the updated title. It provides no screen timestamp.

For each launch, `evidence.appKitEdits.insertTextMs` and
`evidence.appKitEdits.postInsertAckMs` line up with the 20 entries in
`editAckMs`. Add the two durations for the same edit to recover its total.
Percentiles summarize each series independently. The initial caret insertion
has separate `firstInsertTextMs` and `firstPostInsertAckMs` entries.
Those begin at text dispatch, while `first_edit_ack_ms` begins at launch.

## Metal timing during input

```sh
node scripts/perf/run.mjs --suite app --editor --metal-timing --devkit /tmp/candidate \
  --baseline-devkit /tmp/baseline --samples 6 > paired-editor-metal.json
python3 -B -m unittest discover -s scripts/perf/app
```

Use `--metal-timing` with `--input` or `--editor` on macOS. It enables
`HOP_UI_METAL_TIMING=1` in the temporary app and samples
`CACurrentMediaTime()` in the test driver just before each dispatch.
This diagnostic requires one Metal UI stream. Forced CPU, a logged
software fallback and multiple streams fail the run. The extra instrumentation affects
timing, so compare runs with matching flags.

Each launch adds `inputFrames` in dispatch order, including the initial
interaction. The driver bounds each interval by the next dispatch, or by
one last scheduled turn 33 ms after the final acknowledgement. The harness
drains late callbacks for up to 250 ms and joins them by stream and frame.
A frame already acquiring a drawable before dispatch is excluded.
Intervals with no new acquisition, multiple acquisitions, failed commands
or submissions outside the interval contribute no latencies. A unique frame
is only associated **by time**. Caret blinks and other redraws can occur
in the same interval. The trace cannot identify which pixels changed.

Each kit adds a `metalTiming` summary per guest mode, excluding the initial
interaction. Review `intervals`, `presentation`, sample and launch counts
alongside the median of per-launch p50 and p95 values.

- `dispatch_to_submit_ms` ends at the presenter's CPU marker just before it
  registers callbacks and commits the Metal command buffer.
- `drawable_wait_ms` measures acquisition of the drawable and `encode_ms`
  runs from acquisition to that CPU marker. Both are contained within
  `dispatch_to_submit_ms`. Work before acquisition is also part of that total.
- `submit_to_gpu_start_ms` measures the gap between the CPU marker and
  reported GPU execution. This includes callback setup and commit overhead
  as well as any wait for the GPU.
- `gpu_ms` measures the command buffer's reported GPU start to end.
- `dispatch_to_gpu_end_ms` measures dispatch through reported GPU completion.
  GPU metrics require a finite start at or after the CPU marker and a later
  finite end. GPU completion can follow the next input dispatch.
- `dispatch_to_present_ms` uses the drawable's reported presentation time
  in `presented_s`. A reported zero is a skip. Missing, skipped or inconsistent
  timestamps contribute no latency. Some virtual displays report none.

The usual guest acknowledgement metrics remain in `metrics` and paired
deltas. Single-build history excludes frame diagnostics. Paired runs add
`metal_*` deltas for per-launch p50 and p95 values only when both launches
have all 20 steady intervals for that metric. For example, a missing GPU
timestamp can exclude a GPU block while leaving CPU submission intact.
Missing presentation evidence never becomes a zero latency. Compare
`dispatch_to_gpu_end_ms` directly. Adding phase percentiles can combine
values from different frames and produce a misleading total.

The [first command buffer](macos.md) is recorded separately for each
process. Its `metal_first_command_*_ms` deltas use one observation per
launch, independent of the 20 steady input intervals.

For pacing across the full launch, read the [Metal presentation
intervals](macos.md) under each sample's `evidence.metalPacing`. These
include redraws between inputs and the pauses introduced by the driver.
