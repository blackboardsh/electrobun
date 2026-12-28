# Packaged Bun and WebKitGTK comparison

This manual Linux diagnostic compares two local canary payloads built with
published Electrobun kits. It runs on x64 and arm64. The app requests native
RPC and the system WebView. Use a separate report for default WebSocket RPC,
CEF, Spark or a real display.

## GitHub Actions

Use **Packaged Bun and WebKitGTK performance** with two exact published
Electrobun beta versions. Start with the same version in both fields to
measure ordinary variation. For example, to run the same-kit control on
both Linux architectures, then the comparison, use

```sh
gh workflow run webview-performance.yml -f baseline=2.0.9-beta.59 -f candidate=2.0.9-beta.59
gh workflow run webview-performance.yml -f baseline=2.0.9-beta.59 -f candidate=2.0.9-beta.62
```

The workflow uses three click intervals by default. Pass `-f multigap=false`
to use only 50 ms, or `-f arch=x64` or `-f arch=arm64` to select one host.
Each job pins the same installed Hutch executable for both builds. Check
its version and hash in the JSON report before comparing separate jobs.

Download `bun-webview-<arch>-<attempt>` from the run. Confirm `status` is
`passed`, both app receipts match the intended versions, and each
`balancedBlocks` entry has all four blocks. Keep the two architecture
reports separate. For input, inspect `byGapMs` first. A 16 ms polling loop
can place two clicks on different sides of a timer tick even when the
requested intervals differ by only 8 ms.

## Run manually on Linux

Use a full checkout with Node 24, Python 3.9+, one pinned Hutch executable
and its Bun runtime. Use the same Hutch for both kits. Install the Linux
libraries from the Studio job in performance.yml, plus zstd for unpacking.
Run in a clean, otherwise idle job, from the repository root.

```sh
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends libasound2t64 libwebkit2gtk-4.1-0 libgtk-3-0 libayatana-appindicator3-1 libpipewire-0.3-0 librsvg2-2 libvulkan1 mesa-vulkan-drivers libgl1-mesa-dri fonts-dejavu-core xvfb xauth zstd dbus-x11
python3 -m venv "$RUNNER_TEMP/webview-python"
export PATH="$RUNNER_TEMP/webview-python/bin:$PATH"
python3 -m pip install python-xlib==0.33
python3 -B package/scripts/perf/webview/test_paired.py
export ROOT="$(mktemp -d)"
node --input-type=module <<'JS'
import { stage } from './package/scripts/perf/app/published.mjs'
const { arch, platform } = process
const target = 'linux-' + arch
for (const version of ['2.0.9-beta.59', '2.0.9-beta.62']) {
  await stage(process.env.ROOT, version, { target, platform, arch })
}
JS
dbus-run-session -- python3 -B package/scripts/perf/webview/paired.py \
  --baseline-devkit "$ROOT/2.0.9-beta.59/kit" --devkit "$ROOT/2.0.9-beta.62/kit" \
  --hutch "$(hutch self path "$(hutch --version)")" --output "$RUNNER_TEMP/bun-webview.json"
```

If CI has already called `stage()`, reuse its two kit roots with sibling
`electrobun-artifacts.json` and `core.tar.gz`. Preserve the JSON on failure.
The script rechecks the release version, target, ABI and archive digest.
It checks the packaged launcher, Core and native wrapper against the staged
files, requires identical Bun bytes, and records Hutch, Bun, fixture and
payload hashes. Build and unpack time are excluded. It runs the extracted
canary payload directly without installing or publishing it.
For an A/A control, pass the .59 root to both options and set
`--version 2.0.9-beta.59`. A separate `--baseline-hutch` changes the
fixed-gap comparison to one of paired toolchains.

## Read the results

Each kit gets one excluded warmup. Four ABBA blocks by default yield eight
measured launches per kit. Every launch uses a fresh app profile on a shared
private Xvfb software display, with warm OS caches. Use `--blocks 8` for more
data and `--idle-seconds 30` for longer idle windows. Keep architectures,
runner configurations and WebKit versions separate.

* Launch timing starts immediately before spawning the packaged launcher.
  Readiness means the driver's receipt of a Bun log after the page verified
  its button was visible and hit-testable. The first click uses XTest on the
  private display. Its receipt includes window discovery, input routing,
  WebView-to-Bun native RPC, validated reply, DOM mutation and the return
  message through Bun stdout. These are software acknowledgements. There is
  no measurement of paint, GPU time, physical input or screen presentation.
* By default the next 20 clicks are paced 50 ms after each receipt. Per-launch p50 and
  p95 cover dispatch to receipt. Event-to-DOM uses the page clock, starts
  inside the click handler and ends after changing the button text. Coarse
  WebView clocks may report zeros. No cross-process clock subtraction is used.
* Idle starts after 1.5 seconds of settling. The tree includes the launcher,
  Bun and identified descendants present at both endpoints. Xvfb is excluded.
  CPU uses Linux user and system ticks, with 100% representing one logical
  core. Summed RSS counts shared pages repeatedly. PSS is available only
  when every process allows reading its rollup. Process churn, PID reuse or
  missing WebKit web-process evidence omit the tree estimates. Short-lived
  helpers between snapshots can escape detection. Inspect each idle record
  and the complete block count before quoting results.
* `bun_voluntary_switches_per_s` sums voluntary context switch deltas across
  every live Bun task over the measured thread interval. These scheduler
  events include threads entering blocking waits. Device wakeups and timer
  firings require separate measurement. Missing threads, reused IDs, lost
  access or invalid counters omit only this rate. See `idle.bunThreads` for
  individual task IDs, start ticks, counters and any limitation. Threads
  that start and finish between the two snapshots can escape detection.
* After idle, the driver requires one more trusted click without first moving
  the pointer or sending an RPC. It validates the next ID, Bun response and
  DOM text using the same checks as the other clicks. Its record lives in
  `afterIdleClick`, with separate `after_idle_*` metrics. Warmups skip this
  step. Steady input summaries exclude this click.
* Differences are candidate minus baseline. Each balanced block averages
  two adjacent reversed-order differences. Missing values invalidate that
  metric's block. Medians and MAD are diagnostic and carry no release gate.

Windows needs a WebView2-aware driver and tree accounting. macOS needs a
WKWebView driver and separate attribution of WebKit helpers hosted outside
the app's process tree. Neither platform is covered by this Linux report.

## Check sensitivity to the input gap

Run the same command with `--multigap` and a separate `--output` path. This
diagnostic requires the same Hutch binary, Bun runtime and fixture source
hashes for both kits. Try A/A first. The original 50 ms schedule remains
the default for the Python CLI. The added clock fields change the fixture hashes, so keep
reports from different fixture revisions separate.

After the initial click, each launch uses all six permutations of 42, 50
and 58 ms in 18 steady clicks. The sequence rotates by one triplet per
adjacent pair. Both kits in a pair receive the same order. Each gap appears
six times in a launch. Every ordered transition occurs twice around the
cycle, with one wraparound transition omitted at the end of a launch.

Read `samples[].clicks[]` in click ID order. Each clock is local to its owner.

* The driver records `dispatchAtMs` and `receiptAtMs` relative to launch.
  `requestedGapMs` is the sleep target. `actualGapMs` spans the prior
  receipt through dispatch, including driver and scheduler overhead.
  `receiptIntervalMs` includes dispatch and the subsequent acknowledgement.
  For the first click the requested gap is null and the previous receipt
  is the ready message.
* WebKit records `eventAtMs` and `domAtMs` on its performance clock.
* Bun records `bunAdvanceMs` and `bunReportMs` at entry to the matching
  request and acknowledgement handlers. `bunAdvanceToReportMs` includes
  returning the RPC reply, WebKit processing and delivering the DOM receipt
  back to Bun. The timestamps alone cannot isolate time in a queue.

`byGapMs` keeps each requested gap and kit separate. Click distributions give
the count, median, median absolute deviation and nearest-rank p95. The
`launchMedians` comparison uses one median per launch and gap to compute
paired differences and balanced blocks. First clicks and warmups are excluded.
The multi-gap report omits pooled steady-input percentiles. Check the actual
gaps before interpreting differences. Clicks within a launch share state.

For example, a 16 ms poll could align receipts to multiples of the interval.
Changing the gap can move the request across the next poll boundary.
Compare the receipt intervals and Bun handler intervals across gaps.
This tests sensitivity to the input schedule. It cannot establish the
mechanism by itself or predict latency for arbitrary human input.
