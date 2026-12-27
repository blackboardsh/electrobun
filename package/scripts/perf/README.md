# App performance

Run from package with Node 24 and Zig 0.17. Use a matching, trusted devkit for
the graphical tests. Keep those windows visible and run one suite at a time.

```sh
hutch test:perf --suite ui --samples 60
hutch test:perf --suite app --devkit dist --samples 5 --idle-seconds 10
hutch test:perf --suite app --devkit dist --samples 5 --cpu
hutch test:perf --suite ipc --devkit dist --samples 30
```

The equivalent direct entrypoint is `node scripts/perf/run.mjs`. The [UI suite](ui/README.md)
checks pixel parity and times layout, large editor interactions and CPU frame
preparation. [Studio](app/README.md) measures both guest formats on macOS.
[IPC](ipc/README.md) exercises a real WebView. The DOM acknowledgment and next
animation callback are input-response proxies. Measure physical input and scanout
externally. For Spark host counters enable HOP_UI_PROFILE=1. Submission time
does not establish GPU execution time.

Save stdout as JSON. Add `--history /path/to/history.jsonl --runner mac1-2x-ac`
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
