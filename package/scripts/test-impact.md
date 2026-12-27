# Test impact report

Run from the checkout or its `package` folder with Node 24 and Git. Pass
the last successful full run’s commit on the same target and configuration,
then the revision being tested. Both must be available locally.

```sh
node package/scripts/test-impact.mjs "$BASE_SHA" HEAD > impact.json
node --test package/scripts/test-impact.test.mjs
```

This tool is **report-only**. Every result has `requiredCoverage: "full"`.
Keep all existing workflows and release gates. No job, test or Kitchen category
may be skipped from this report. No uncommitted changes are analyzed. Use
the actual tag range for releases, since the final commit often only bumps
versions. The caller must establish baseline success and toolchain equivalence.

## Reading the report

- `changed` uses full repository paths. A rename contributes both paths.
- `recommendations` gives a representative reason chain from a changed input
  to a suite on each affected platform. It records the Git revision where
  the chain exists. The planner walks the reverse graph on **both** trees so
  deleted dependencies still have consumers. It reads tracked blobs without
  importing code from the revisions being analyzed.
- `testFiles` lists candidate fixtures and source contracts, including tests
  that inspect wrapper text. Source filenames in test strings are matched
  conservatively, so this list can include duplicate basenames. It does not
  imply registration in any particular test runner.
- `fallback` records missing history, empty or large changes, unknown paths,
  build or policy changes, ABI inputs and unmapped sources. Even an empty
  list does not certify dependency completeness.

Suite IDs use the form `platform/suite`, with `linux`, `win` or `macos`.
Treat each suite as a whole, preserving renderer, SDK, architecture, target
and stateful test order. `test:*` names identify Hutch tasks from `package`.
`test:vm` means full primary VM coverage. `architecture-checks` means the
secondary job against its verified devkit, including native SDK architecture
tests (`sdk-architecture`). `spark-kitchen` covers release Spark Kitchen
checks. Remaining names identify workflow groups, including the prototype
mobile probes. This is a test-family inventory, not an executable matrix.

## Comparing with an actual failure

Provide a third argument containing the full tested SHA and failed groups.
Derive it independently from the completed workflow and test diagnostics.
An unknown group counts as a miss. Missing or mismatched revisions and
malformed comparisons fail the comparison command. The raw predictions
are checked even when a fallback reason would require everything.

Example using the prior successful beta.47 and the three failing secondary
architecture steps in [beta.50](https://github.com/blackboardsh/electrobun/actions/runs/51418741909).

```sh
echo '{"head":"fd0c7d9aee7c084d93754a9fba11e483e16a091e","failures":["linux/architecture-checks","macos/architecture-checks","win/architecture-checks"]}' > observed.json
node package/scripts/test-impact.mjs 045488a1 fd0c7d9a observed.json
```

Inspect `comparison.unpredicted`. A miss needs investigation. This broad
example covers all three groups but cannot prove the safety of narrowing.
A passing full run alone provides no evidence about missed failures.

## Limits before any selection

The scanner models quoted local native includes, Zig imports and embeds,
literal relative JS/TS imports, known staged inputs and runtime dependencies.
It cannot resolve conditional compilation, dynamic paths, every generated
resource or general foreign-language call graphs. SDK and runtime families
are deliberately broad. Before enabling selection, compare these predictions
with target-specific compiler dependency files, bundler inputs and actual
artifact provenance. Maintain explicit runtime and fixture registration
edges. Replay failures and mutations, record fallback and miss rates and
estimate runner time separately from elapsed time. Continue periodic and
release full runs regardless of selection.
