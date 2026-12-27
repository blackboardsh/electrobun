# Spark desktop performance on macOS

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
launcher groups. It excludes one warmup per mode, alternates launch order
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
