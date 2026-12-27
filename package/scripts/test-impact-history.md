# Release timing and test impact history

The [offline replay](test-impact.md#replay-a-release-window-offline) applies
the current planner to past releases. This companion report tracks the
forecast available at the time of each release. It always requires full
coverage. **Keep every release check enabled.**

## Inputs

Use the replay's saved directory format. Keep each collection in its own
directory and preserve the original evidence.

- `runs.json` contains the release workflow run list. Include the last full
  green baseline. Only completed successful or failed release tag pushes
  qualify. Dispatches can check out a different SHA.
- `<id>.json` contains the array of all job pages for that release run ID.
  Fetch every attempt with `filter=all` and `gh api --paginate --slurp`.
- Optional `<id>.impact.json` holds the original `impact.json` artifact
  from the performance workflow or the original output of
  `node package/scripts/test-impact.mjs "$GREEN_SHA" "$RELEASE_SHA"`.
  Use the exact full release SHA. Supplying an observed-failures comparison
  or a report for a different head fails the command.
- Optional `<id>.impact-meta.json` records when that forecast was preserved.
  For example, `{"capturedAt":"2026-12-27T17:00:00Z","attempt":1}`.
  Use the original trusted artifact creation time in UTC. The optional
  attempt number refers to the release workflow. Leave metadata absent
  when timing is uncertain. File modification and download times cannot
  establish when a prediction was made.

Check repository, ancestry, target and toolchain compatibility separately.
The report reads local JSON without running Git or downloading artifacts.
It trusts the supplied timestamps and previous summary. Digests detect
conflicting snapshots and cannot authenticate their origin.

## Updating history

```sh
node package/scripts/test-impact-history.mjs "$FIRST" > history-1.json
node package/scripts/test-impact-history.mjs "$NEXT" history-1.json > history-2.json
node --test package/scripts/test-impact-history.test.mjs
```

Always write a fresh output file. The next collection can overlap earlier
runs. A retry needs all its earlier job pages. A refresh can reuse its
stored forecast when both forecast files are absent. Conflicting reports,
changed prior attempts, stale snapshots and incomplete pages fail closed.
`excluded` lists the ineligible IDs from the latest collection.

## Interpreting results

- `pre-start` means the forecast predates release creation. `during` means
  the run had started and the forecast preceded `cutoff`, the earlier of
  the first failing step's start and the first attempt's last job end.
  A failed job without step timing uses its start. Captures at the cutoff
  or on later attempts are `late-in-run`. Captures at or after the final
  job end are `retrospective`. Missing and undated predictions stay visible.
- Only the first two timing classes can earn predictive credit. The exact
  baseline SHA must have completed the replay's green matrix in the same
  workflow before the forecast and release. An early failure still tests
  a forecast. A green run with coverage gaps cannot validate it.
- Every scored failure counts, even on policy fallback. An unmapped failure
  counts as a miss. Unscored failures have `predicted: null`. The input
  counters group fallback reasons, so a path can contribute to more than
  one category. `unknownOrPolicyInputs` includes build and policy inputs.
- `runnerSeconds` includes the seed run and physical retries. Carried jobs
  count once on their first attempt. `elapsedSeconds` spans release creation
  through the last job end, including queues and waits between retries.
  Neither duration estimates billing or potential time savings.
