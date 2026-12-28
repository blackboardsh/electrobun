# Packaged sidecar checks

Run the **Packaged sidecar compatibility** workflow on a release tag. Set
`release_run` to the numeric ID from that tag’s **Build and Release** run.
The workflow checks the tag, commit, devkit version, native architecture and
Hutch pin before building any apps. It reuses release artifacts while they
are available. It does not publish an application.

`target=all` uses six native desktops. Select `primary` for Apple silicon,
Linux x64 and Windows x64, or choose one desktop. Leave `suite=both` for the
CI matrix. Each app is built once and launched twice.

- `parents` compiles the SDK hosts, including both Spark optimization modes.
  Each runs a declared reader and checks the result and process exit.
- `helpers` runs a Bun app with the selected worker adapters. It checks
  the packaged files, runtime sharing, exact output, exit status and
  cleanup. Each role is tested independently.

CI sets `ELECTROBUN_CI_EXCLUDE_COTTONTAIL=1` for both roles. The summaries
mark these runs as partial and list the selected adapters. The local
commands below include Cottontail when this variable is unset. An explicit
`--only cottontail` conflicts with the exclusion and fails.

Windows ARM64 omits Odin. The pinned Cottontail runtime needs an ASCII
executable path on Windows. Its two packages use an ASCII path under
`RUNNER_TEMP`. The other SDK hosts exercise a Unicode path.

## Local runs

Use the matching checkout, unpack its native kit into `package/dist`, and
use the pinned Node, Zig and Hutch toolchain on an interactive desktop.
From the repository root, run either command. On Linux, start a D-Bus
session and Xvfb as in the workflow if there is no display.

```sh
node package/scripts/packaged-sidecars/parents.mjs
node package/scripts/packaged-sidecars/helpers.mjs
```

Use one `--only` flag with a comma-separated list to focus either command.
For example, run a single Cottontail worker in a Bun app with

```sh
node package/scripts/packaged-sidecars/helpers.mjs --only cottontail
```

Helper names are `spark`, `bun`, `cottontail`, `zig`, `rust`, `go`, `odin` and
`binary`. The app always uses Bun. Both `spark` and `bun` select a pair of
workers to check runtime sharing. Only the `binary` helper and the parent
suite build the Zig reader. To investigate one host, use
`parents.mjs --only go`. The Spark host names are `sparkSmall` and `sparkFast`.

The parent suite supplies a signed reader on both Mac architectures.
It prepares the temporary Intel fixture before packaging because Zig can
emit an unsigned Intel binary. The helper suite uses the unmodified compiler
output. Both suites verify byte-for-byte preservation of the prebuilt reader
in dev packages. Release signing is tested separately in Hutch.

The summary lists supported and selected runtimes. A subset is marked
partial and must be followed by a full run for comprehensive validation.
Each command prints its diagnostics directory. The workflow keeps the
JSON summaries and per-phase logs even
when a test fails. A run covers app launch and restart. Installer replacement
and rollback have separate lifecycle tests.
