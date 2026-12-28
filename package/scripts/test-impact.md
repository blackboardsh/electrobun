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
and stateful test order. `test:*` names identify Hutch tasks from `package`
except for the three Kitchen tasks listed below.
`test:vm` means full primary VM coverage. `architecture-checks` means the
secondary job against its verified devkit, including native SDK architecture
tests (`sdk-architecture`). `spark-kitchen` covers release Spark Kitchen
checks. Additional recommendations include manual probes and native build
steps. They do not imply that a job already runs in release CI.

- `core-sidecars` covers the Core Zig build step `test-sidecars`. `sidecar-rpc`
  covers the packaged Bun and Cottontail apps using the Zig echo reader.
  `spark-worker` runs during native devkit staging on each host.
  `spark-sidecars` covers both Spark optimization modes with the release
  devkit and pinned Hutch, including the teardown witness and macOS signature
  checks. The portable probe also exercises Bun helper cancellation and
  packaged Bun-to-Zig RPC on Windows, Linux and macOS. Earlier revisions
  retain macOS-only attribution for the packaged probe.
- `posix-sidecar-owner` covers launcher and supervisor generation ownership
  on Linux and macOS. The manual `launcher-stdio.yml` check with
  `targets=posix` builds the matching executables for crash, replacement,
  descriptor limit and legacy compatibility tests.
- `launcher-relaunch` covers the launcher Zig build step `test:relaunch`.
  `launcher-arguments` covers the launcher's argument forwarding integration test.
- `native-installer-lifecycle` covers installed Windows and Linux launches.
  `headless-installer` covers unattended installation and delta updates.
- `test:windows-release-contract` includes the signing batch tests.
  `windows-signing-certificates` covers the separate Windows certificate
  lifecycle fixture. It creates and removes a temporary signing identity
  on x64 at release. The Windows native diagnostic workflow accepts
  `signing=true` for either or both architectures. Both workflows require
  `ELECTROBUN_WINDOWS_SIGNING_TESTS=1` for that extra check.
  `test:windows-signing` runs the signed updater lifecycle on both Windows
  architectures. The signing
  helper also feeds the portable updater and managed-service fixtures.
- The native SDK compiler pins affect the secondary architecture harness
  and the `dev:test` Node tests in the primary release VM checks.
- `linux/windows-core-fixtures` covers the same-run synchronization
  fixture producer. Only its package contract step gets failure attribution.
  The Windows ARM release host still executes the full native and emulated
  x64 matrix in `win/architecture-checks`. The separate
  `win/windows-core-comparison` diagnostic runs staged and locally built
  binaries side by side in `windows-native-harness.yml` with
  `core_architecture=true`. Neither new group earns candidate time.
- `win/windows-zig` covers the separate Windows build comparison in
  `performance.yml`. Changes to the shared project scheduler also select
  `test:windows-release-contract`. The diagnostic measures isolated builds
  of the launcher, Core, UI and extractor.
- Run `test:rust-webview-observations`, `test:go-webview-observations` and
  `test:zig-webview-observations` from `kitchen`. Each task builds a separate
  fixture with the host compiler. Rust also consumes `kitchen/Cargo.lock`.
- `spark-sdk` covers the portable SDK, projected Zig host and native runner
  build arguments in the Linux x64 build. It also covers Cursor Bunny
  through the archived compiler and guest workers, plus the native fuel
  meter. The meter uses the revision’s literal list of template directories,
  their top-level TypeScript sources, the Spark SDK and the release build’s
  zwasm checkout. An unreadable list retains all Spark template sources and
  records fallback. `spark-native-build` also records
  the runner build manifest and conditional zwasm patches. Patches retain
  full fallback. The replay leaves generic build failures unattributed.
- `macos/macos-launch-events` runs a signed scratch app through LaunchServices
  against the staged devkit on both Mac architectures. It checks one cold URL,
  a warm URL and a file open after a delayed subscription in the same process.
- `test:desktop-contracts` checks the SDK mocks and desktop entry points
  without building native binaries. Preflight runs this subset before a
  release. Each primary VM covers it within the regular `test:unit` command.
  The recommendation reads the list from each revision of the Hutch config.
- `test:unit` expands the package's configured Bun test paths. Directory
  arguments exclude Node fixtures. Named files and the explicit Node commands
  chained to the unit task are tracked separately. A primary `test:vm` job
  gets a recommendation when its runner invokes the task and the change
  reaches a registered fixture directly or through imports. Secondary jobs
  run a different schedule. The planner checks their explicit test commands
  separately. A matching basename is insufficient evidence of execution.
- `test:managed-services` follows its own configured Bun command, including
  its SDK consumer test. Changing a focused entry point can affect that
  consumer through the package export map even without a direct relative
  import. Inspect the recorded revision and dependency chain before relying
  on a match. Dynamic registrations and unfamiliar platform guards still
  require full validation.
- `linux/spark-bindings` includes the template catalog, 3D, tab and scene
  tests and the public SDK inventory. The isolated inventory step reads
  Zig Core and the Bun runtime exports. The Zig subset also runs during
  `dev:test` and release preflight without the browser compiler.
  Individual Remix tests recompile edits from the original main and
  artwork modules. Tab Browser also supplies the Kitchen tabs fixture.
  The browser kit build includes compilation and archiving, so a failure
  of the enclosing step cannot identify a particular test.
- The planner reads literal wrapper source lists from each revision of
  `package/scripts/native-wrapper-build.mjs` without running the module.
  A moved unit retains both sets of consumers. An unreadable list or a
  missing unit broadens native coverage and flags fallback. The macOS
  CoreText implementation also feeds the Spark wrapper build. Both Mac
  build jobs link the C++ text test against the release object. The full
  Mac VM also exercises the bitmap from Bun in `test:unit`.
- `wgpu-cube` runs a CPU test double against the staged Dawn headers.
  Changes to the shared cube implementation, test, Dawn pin or runner
  warrant both architectures on all three platforms. A platform wrapper
  change recommends the same check on that platform. The fake exports
  also exercise Linux CEF parent lifetime and Windows sessions. The
  macOS WebView resource fixture uses the fake directly. These tests
  provide no evidence of hardware rendering speed or presentation latency.
- The UI host dynamically loads the frame timer. A host change reaches all
  three wrappers and their staged export check. A GLib timer change reaches
  the Spark host and both Linux release builds. Windows timer fixtures run
  in the native diagnostic and desktop validation. AppKit timer coverage
  shares the macOS WebView focus harness.
- `macos/spark-managed-updates` follows the staged release kit, local AOT
  host, helper and scripted AppKit decisions. Only Apple Silicon runs the
  installed update and state restoration step. The separate Linux menu
  fixture runs via `spark-host` with the shared JSON menu parser.
- `spark-metal-presenters` covers the AppKit menu, pointer passthrough and
  two macOS pixel tests. It also checks the scheduling hook in the staged
  Dawn library even on a host without a GPU.
  `spark-native-presenters` follows the Linux and Windows fixtures separately
  through their shared launcher. A shared bitmap header or staged shader
  change reaches both. The Linux-only `spark-x11-exposure` runs the staged
  app on a private Xvfb display and checks the pixels after two kinds of
  exposure in automatic and forced CPU modes. The `spark-host` suite also tests retained
  frame recovery after a lost submission. Its manual Linux job runs the
  compiled AOT bridge with pinned WABT, independently of the offline compiler
  checks. The planner follows the guest, bridge, compiler and workflow inputs.
- `packaged-parents` and `packaged-helpers` are separate manual checks for
  an exact release tag. Their fixtures, build inputs and SDK dependencies
  map to the [sidecar matrix](packaged-sidecars/README.md). Their results
  do not count as saved release time.
- `spark-sockets` runs through the Linux host script and a separate step
  on Windows and macOS. `spark-kitchen` includes its launched relaunch
  fixture and its ray checks, which translate a query shader on macOS.
- `spark-studio` recommends measuring the packaged releaseSmall and
  releaseFast apps. Use the [published-kit driver](perf/app/published.md)
  with a kit that contains the runtime change. The planner follows the
  shared app fixtures and scopes the input drivers to supported hosts.
- `spark-scene` is the CPU comparison in the Linux and Windows
  `spark-host` workflow. It compiles the shared compositor with a simulated
  readback and sink. Changes to the real caller also warrant this check.
  The fixture cannot establish GPU or display latency.
- `linux/spark-scene-idle` exercises scene wakeups and input in packaged
  releaseSmall and releaseFast apps. Replay recognizes the Linux x64
  build only. `linux/linux-cef-lifecycle` checks the Bun + CEF Kitchen app.
  Failures in that probe are reported by the enclosing VM or architecture job.
- `linux/cef-isolated` covers both Linux release architectures. The verifier
  runs the decoder selected by `build_cef_output.sh` in each revision,
  including the earlier PNG-only test. It also checks vendor CEF, the
  staged native wrapper and resource handling independently of Kitchen.
  The shared decoder reaches macOS and Windows through the native wrappers.
  The PDF fixture follows its includes into the two Linux output probes,
  `macos/macos-cef-resources` and `win/test:windows-cef-lifecycle`.
  Editing the verifier or its Dockerfile still requires full validation.
- `macos/macos-cef-resources` checks resource ownership with the CEF helper.
  `win/test:windows-sessions` checks session isolation and UI reattachment.
  The Windows focus, menu, CEF lifecycle and browser behavior probes also load
  the staged wrapper. Replay scores only the separately named release steps.
- Windows desktop preparation follows the actual PowerShell invocation in
  each workflow revision. `win/source-desktop-smoke` uses Windows PowerShell
  directly and remains a manual diagnostic outside release savings estimates.
- `spark-rpc` is the manual macOS timer comparison in `performance.yml`.
  It instruments the native scheduler and links the bridge and Zig SDK.
  `performance-contracts` identifies Node and Python harness tests. All
  these diagnostics remain advisory and outside release savings estimates.

The shared CEF resource route vectors reach JavaScript, Go, Odin, Rust
and Zig through runtime reads and embeds. The two JSON fixtures for
sidecars and RPC are tracked through imports
and Zig embeds. They still trigger full fallback, as do installer, config
and launcher sources. The planner models the association metadata contract
even when the external packager that writes it lives outside this tree.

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

## Replay a release window offline

Save the workflow-run list and one paginated jobs response per completed tag
push. Include one earlier healthy run to seed the window. Use `filter=all`
to retain first-attempt failures and `--slurp` even for one page.

```sh
set -eu
D=$(mktemp -d)
R=repos/blackboardsh/electrobun/actions
gh api "$R/workflows/release.yml/runs?per_page=16" > "$D/runs.json"
for id in $(node -e '
  for (const r of require(process.argv[1]).workflow_runs)
    if (r.event === "push" && /^v\d/.test(r.head_branch) &&
        ["success", "failure"].includes(r.conclusion)) console.log(r.id)
' "$D/runs.json"); do
  gh api --paginate --slurp "$R/runs/$id/jobs?filter=all&per_page=50" > "$D/$id.json"
done
node package/scripts/test-impact-replay.mjs "$D" > "$D/replay.json"
node --test package/scripts/test-impact*.test.mjs
```

The replay itself has no network or workflow side effects. It checks page
counts, run IDs, commit identities and attempts, then picks the latest
successful ancestor with completed matrix coverage before each release was
created. Fetch enough Git history for this. Dispatch runs can use a different
checkout from their metadata SHA and are excluded, as are cancelled runs.
Rows lacking a baseline remain visible but are excluded from totals.
Check target and toolchain equivalence when interpreting the comparison.

Each failed step counts once. A failed job with no failed step adds one
unmapped failure. Inspect `misses` even on full fallback. Unrecognized
steps, including infrastructure failures, are counted as misses. GitHub
can repeat completed jobs with new IDs on retries. The report counts
matching name, start, end and conclusion tuples once per run. Runner
seconds include distinct retries, not queue time, pricing or wall time.

Standalone callback, installer, launcher, Spark SDK, presenter, socket
and sidecar steps have separate failure mappings. Windows release contracts
and the opt-in certificate test also have distinct mappings. Verification
of Kitchen signatures stays unmapped. A step running several commands
identifies only the whole group. For example, the launcher argument
step also runs the packaged desktop relaunch test in beta.57. An earlier
failure of this step cannot establish a relaunch failure. These mappings
do not change the baseline matrix or earn manual candidate time.

Four more release steps run subsets of existing suites. Kitchen quit
exit codes and WebView delivery/RPC backpressure run files from
`test:unit`. The cold Windows ZIP test filters a file from
`test:windows-release-contract`. The template acceptance harness runs a
`test:templates` fixture before testing published templates. The separate
Kitchen runner tests, typecheck and artifact checks have no equivalent
planner suite. Across the 16 saved runs through beta.59, the four
mappings account for 204 successful steps in successful final-attempt
jobs (48, 48, 30 and 78 respectively). None failed. The original beta.58
and beta.59 advisories returned empty predictions on large diffs, so
their Windows architecture and macOS desktop smoke failures respectively
remain misses despite full validation.

Only successful comparisons with the known target counts, no retry
failures, nonempty predictions and zero fallback reasons qualify for the
manual candidate estimate. It sums only final successful VM, architecture,
Spark Kitchen, UI and Warren test step durations outside the prediction.
It gives no credit for install, setup, upload, signing or publishing work.
This is elapsed test work to investigate for future manual validation,
not a release time saving. Release coverage stays full.

### Initial replay on December 26, 2026

Starting from beta.39, the initial planner at `ef6740fb` compared 12 runs
through beta.54 (10 successful and two failed), excluding three cancellations.
Across 304,726 runner-seconds and all attempts, 10 of 13 failed steps were
predicted. One mapped miss was [Warren browser state in beta.41](https://github.com/blackboardsh/electrobun/actions/runs/50985006662/job/157401822880).
Two steps had no matching test family, [Kitchen codesign in beta.52](https://github.com/blackboardsh/electrobun/actions/runs/51447401469/job/158981646436)
and [artifact upload DNS failure in beta.54](https://github.com/blackboardsh/electrobun/actions/runs/52006773338/job/160837745078).
All 12 comparisons required fallback, including version and configuration
changes. Zero runs qualified and zero runner-seconds were credited.

The follow-up models command launches and compiler selection. The beta.41
diff changed the Hutch pin in `package/hutch.config.ts`. Hutch drives the
Warren test tasks and compiles the browser fixture. This dependency warrants
running the suite regardless of what caused the switch-state assertion.
Replaying the same data after adding these edges covered all 11 mapped
failures. Both operational failures stayed unmapped and all 12 runs still
required fallback. This is an in-sample correction. Validate against new
runs before drawing conclusions about prediction accuracy.

### Replay through beta.55

The 13 comparisons after the beta.39 baseline used 329,669 runner-seconds.
All 13 required full fallback. The additional mappings preserved the same
12 predicted failures out of 14 failed steps, both unmapped failures and
zero manual candidate seconds. Counting each physical execution once,
the three Kitchen callback tasks accounted for 240 successful steps and
4,978 runner-seconds. This is measured work, with no assumed savings.

### Combined API validation on December 27, 2026

The [initial API matrix](https://github.com/blackboardsh/electrobun/actions/runs/52077780848)
passed all six targets. In the [combined matrix](https://github.com/blackboardsh/electrobun/actions/runs/52089278181/job/161063966483),
the ARM64 Mac job reported two failures in the native test group. File drops
and the private clipboard both exercise malformed file URLs. Reproduce the
group comparison for this job from the repository root.

```sh
echo '{"head":"7ae1afdbb7771805c486bf6a177b16d725ce060f","failures":["macos/test:macos-native"]}' > observed.json
node package/scripts/test-impact.mjs d6c9f644 7ae1afdb observed.json
```

The planner recommended that group and both fixture scripts. The 456-file
change triggered full fallback. To check the narrower dependency independently,
the planner suite now changes only the shared file URL header in its graph
and requires both fixture chains. This comparison covers one observed group
and cannot justify omitting other suites.

The [Intel Mac job](https://github.com/blackboardsh/electrobun/actions/runs/52089278181/job/161063966021)
also timed out in two catalog-wide checks during `test:templates`. Include
`macos/test:templates` in the observed failures above to check both jobs.
The original prediction included published template acceptance and the
manifest test file, but missed the local template task. The updated planner
links template consumers to both suites and tracks file presence for assets
and lockfiles without loading their binary contents. Both observed groups
are covered on replay. The timeout does not establish a product regression
or a causal link to the SDK changes. Retain the original miss in any
prospective coverage statistics.
