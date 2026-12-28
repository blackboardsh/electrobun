# Audit wrapper dependencies against compiler output

Run this advisory check in the checkout that built the native wrapper.
It compares the compiler's inputs with independent [test impact](test-impact.md)
predictions at the same commit. Keep all release jobs enabled.

## Collect a trace

From `package`, use Node 24 and a fresh absolute directory for each build.
Set the target to `linux`, `macos` or `win`. For a cross-build set
`ELECTROBUN_BUILD_ARCH` to the build target (`arm64` or `x64`) for both
commands. Otherwise the audit records the architecture of the Node process.

The release workflow collects these traces for all six targets. It uploads
only the audit JSON as a separate Actions artifact and continues full validation
regardless of the predictions. To repeat locally, use the same checkout and
normal build command between the two audit calls. Export the trace directory
for the build so the wrapper compilers emit their dependency files.

```sh
node scripts/test-impact-native.mjs "$target" "$trace" --init
ELECTROBUN_NATIVE_TRACE_DIR="$trace" hutch build.ts --release --core-only
node scripts/test-impact-native.mjs "$target" "$trace" > native-impact.json
```

* For clang++ and g++ add `-MMD -MF "$trace/$stem.d" -MT "$stem.o"`
  to each compile, with a distinct stem per source. Emit one rule per file
  and omit `-MP`.
* For MSVC add [`/sourceDependencies`](https://learn.microsoft.com/en-us/cpp/build/reference/sourcedependencies?view=msvc-170)
  followed by the existing directory. The compiler creates one JSON file
  per source. This audit covers header includes and rejects module imports.

Keep the trace directory private. Raw compiler output and the checkout
stamp contain absolute paths. Archive the report with the build instead.

## Interpret the report

The report records the checked out commit, target, trace hashes and the
tracked inputs per unit. It counts external paths and untracked files under
`package/vendors/` separately. Tracked vendor files still count as inputs.
The planner reads one immutable Git tree and reuses its dependency graph.

* `missingEdges` lists compiler inputs that the planner cannot reach through
  includes from that specific source. Linking another unit cannot cover a
  missed include.
* `missingSuites` lists absent recommendations for each input considered
  alone on the target platform. Expected suites are `test:vm`,
  `architecture-checks` and `wgpu-cube`. A policy fallback never counts as a hit.
* `status` is `matched` when both checks agree for every observed input and
  `miss` when a complete trace shows a disagreement. Missing, duplicate,
  stale, dirty or unsupported evidence yields `inconclusive`. Inspect
  `issues`, including any untracked project inputs, before attributing a miss.

The report only covers the active native compiler configuration. It cannot
prove coverage for inactive branches, future includes, generated assets,
foreign calls, dynamic lookups or other targets. The [full run history](test-impact-history.md)
remains a separate measure of coverage.
