# Spark system WebView benchmark

Run on a graphical desktop from `package` with a trusted local devkit.

```sh
node scripts/perf/ipc/bench.mjs --devkit dist --samples 30
node --test scripts/perf/ipc/metrics.test.mjs
```

Keep the window visible and uncovered. Linux needs an X11 session. The devkit
defaults to `HUTCH_ELECTROBUN_DEVKIT_ROOT` or `dist`. Choose 1–100 samples.
The probe compiles a small Spark Wasm guest and launches it with the native
runner and an embedded local system WebView. The return value of every RPC
is checked. Results travel over loopback only after the measured interactions.

* `runner_to_first_click_reply_ms` spans runner process creation through the first
  programmatic button click, guest acknowledgment and DOM update. It includes
  WebView startup but bypasses the Electrobun launcher. The two processes use the
  same machine wall clock, so discard runs with clock adjustments.
* Within-page timings use the WebView performance clock. The first click is
  timed separately, followed by 16 warmup calls. Each round measures eight serial
  requests, eight concurrent requests and one click. Serial percentiles describe
  per-round mean RTT. Throughput counts completed requests over concurrent batch
  time only. Coarse timers can produce individual zero-length intervals.
* Click latency covers programmatic dispatch, RPC and DOM mutation. The next
  animation frame callback precedes presentation. Hardware input, GPU execution
  and display latency need independent probes.
* JSON `samples` duration fields contain microseconds. `serial` stores elapsed
  time for all eight requests. Compare metrics on the same OS, renderer and
  devkit configuration. This exercises optional WebView IPC, separate from a
  Spark app using only GPU UI.
