# Compare published Spark apps on CI

The [performance workflow](../../../../.github/workflows/performance.yml)
accepts a manual `studio_version` with an exact published beta version.
Omit `studio_baseline` for a single build. To check variability, set both
versions to the same beta. To compare two releases, keep the hardware,
renderer and workload the same within each job.

```sh
# A/A control on the primary desktop runners
gh workflow run performance.yml --ref main \
  -f studio_version=2.0.9-beta.55 -f studio_baseline=2.0.9-beta.55 \
  -f studio_platform=primary -f studio_workload=all \
  -f studio_cpu=true -f studio_samples=4

# Set CANDIDATE to a published beta version without the v prefix
gh workflow run performance.yml --ref main \
  -f "studio_version=${CANDIDATE:?}" -f studio_baseline=2.0.9-beta.55 \
  -f studio_platform=macos-arm64 -f studio_workload=metal-editor \
  -f studio_cpu=false -f studio_samples=8
```

- `studio_platform` selects `primary` (macos-arm64, linux-x64 and windows-x64),
  `all` (also macos-x64, linux-arm64 and windows-arm64), or any one of these six.
- `studio_workload=all` runs `startup` with five seconds idle, `input` and
  `editor` in sequence. Select `idle` for 60 seconds per measured launch.
  Select `metal-input` or `metal-editor` on one Mac with `studio_cpu=false`
  for separate submission, GPU and available presentation timings.
- `studio_samples` accepts 2, 4 or 8 measured rounds per kit and mode.
  Each kit runs both releaseSmall and releaseFast with a warmup. Two kits
  share the baseline compiler's guest and alternate in ABBA order.
- `studio_cpu=true` forces software. Automatic rendering can fall back.
  The Linux probe uses its own Xvfb software display. The [Windows](windows.md)
  automatic probe checks the same visible view for both kits even when
  renderer logs are unavailable. For input it also waits for the guest
  to confirm a hit on the control. History separates these measurements
  from earlier probes that waited for renderer evidence. A driver API
  alone cannot identify physical hardware.

## Calibrate a comparison on one host

Choose `studio_samples=4+controls` with a `studio_baseline` for five fresh
four-round A/A invocations followed by the requested four-round comparison.
Each workload runs its own controls. With two modes and two apps per mode,
that is 96 measured launches and 24 warmups per workload. For calibrated
idle CPU rates, select `studio_workload=idle`. This also measures macOS
interrupt wakeups or Linux context switches, which are separate counters.
Budget about two hours per host for 96 minutes of idle sampling plus
compilation, warmups and settling. Only this combination gets a 150-minute
job limit. The five-second samples in `startup` and `all` do not qualify
for idle rate alerts.

```sh
gh workflow run performance.yml --ref main \
  -f "studio_version=${CANDIDATE:?}" -f studio_baseline=2.0.9-beta.59 \
  -f studio_platform=primary -f studio_workload=editor \
  -f studio_cpu=true -f 'studio_samples=4+controls'
```

The artifact retains each `<workload>-control-N.json` and the comparison in
`<workload>.json`. Check `pairedComparison.metrics` for eligible controls and
thresholds using the [paired history rules](README.md#paired-history). Missing
or partial measurements can leave a metric without a threshold. A matching
baseline requires identical packaged binaries and a matching profile. The
job fails if five distinct controls cannot be matched. Alerts are advisory.

Hosted runner identities include the Actions run and attempt. Collect fresh
controls for each job. When running `published.mjs` directly on a dedicated
machine, set `STUDIO_RUNNER` to a stable machine, display, refresh rate and
power profile for comparisons over time. Without that label, local runs
receive unique identities. Actions ignores this override.

Each job verifies the official index, target, byte count and SHA-256 before
extracting the Core kit. It checks the manifest and native runtime architecture
before running any kit code. The `studio-<target>-<attempt>` artifact contains
`releases.json` with versioned URLs and digests plus one raw [Studio
report](README.md) per workload. The summary shows measured medians, balanced
candidate minus baseline changes, median absolute deviation and complete block
counts. A missing timing remains unavailable. Guest acknowledgements can
precede display presentation.

Inspect `pairing.control` to confirm matching packaged binaries for A/A.
Runner images, display settings and host load may differ across invocations.
Keep any performance conclusion scoped to matched pairs. These manual results
do not populate a shared historical baseline or alter release gates.

## Replay a collection of trusted artifacts

Keep complete, extracted paired artifacts in separate directories. Retain
the original reports and add new directories over time. Run from the repo
root with Node 24 and supply the directories containing `releases.json`.

```sh
node package/scripts/perf/app/published-history.mjs \
  evidence/run-1/studio-* evidence/run-2/studio-* > observations.json
node package/scripts/perf/app/published-history.mjs --jsonl \
  evidence/run-1/studio-* evidence/run-2/studio-* > pairs.jsonl
```

Use only artifacts from trusted runs. Replay reads the recorded launch
measurements and balanced deltas locally. It checks release receipts for
consistency, reconstructs sample IDs and profile keys, and re-applies the
advisory thresholds in observation order. It does not download or authenticate
archives. Copying an artifact or changing the input order leaves the result
unchanged. Incomplete artifacts and conflicting copies fail validation.

`observations.json` shows the candidate minus baseline median and median
absolute deviation across balanced blocks in the original units. Each
eligible metric includes its own threshold. Only earlier controls with a
matching profile count. A hosted run with its own ID can be tracked over
time without pooling its noise estimates with another machine.

`--jsonl` emits the deduplicated records in the format used by
`run.mjs --paired-history`. For a dedicated host reuse the exact runner
label from the report, including the target and `-local-` prefix. Generate
the file from all archives together to keep backfilled controls in order.
