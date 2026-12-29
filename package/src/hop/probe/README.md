# Spark desktop engine probe

Use zwasm's interpreter for the first native window. It builds with Zig for
all six targets, exposes typed imports and did well on Hello Spark's event path.
Keep the engine behind the host interface. WAMR's fast interpreter is worth
retesting with representative compute-heavy apps.

## Reproduce

On macOS ARM64, use Git, Node, CMake, Ninja, Apple command line tools,
Electrobun's Zig 0.17.1 and installed dependencies in ../../browser/hop.
The pinned zwasm source declares the same Zig version. Recheck compatibility on upgrades.

```sh
ZIG=/absolute/path/to/zig MATRIX=1 ./run.sh
```

The script prints a temporary directory, fetches pinned revisions of
[zwasm](https://github.com/zwasm/zwasm) and
[WAMR](https://github.com/bytecodealliance/wasm-micro-runtime), applies a
Windows ARM64 context register fix to zwasm, and leaves artifacts there for
inspection. Omit MATRIX for native tests alone. The matrix only cross-builds
the zwasm interpreter probe. Windows ARM64 still needs an actual runtime test.

To check the guest commands without building either engine, run
`node /absolute/path/to/probe/fixture.mjs` from an empty temporary directory.
It writes four Wasm files and prints their sizes. The fixture uses the current
Spark SDK with a fixed counter, tray and theme workload so desktop starter
changes cannot silently change the event benchmark.

## What the numbers mean

Sample medians from 11 runs on one macOS ARM64 environment.

| Probe | Stripped bytes | Init through start | Event | Integer loop |
| --- | ---: | ---: | ---: | ---: |
| zwasm interpreter | 499,976 | 195 µs | 172 ns | 60.8 ms |
| WAMR fast interpreter | 280,104 | 2,732 µs | 309 ns | 8.1 ms |
| zwasm JIT, no imports | 1,045,544 | — | — | 3.2 ms |

Init begins after reading the guest (726 bytes in the original run). The probes check window,
tray and signal commands in memory. There is no native UI, process startup
measurement or rendering. Each event sample averages 50,000 guest calls
including the return signal and validation. The compute fixture adds one
million dependent i32 updates per call, warmed once and timed three times.
The interpreter builds enable metering and check that a loop traps.
The two engines count work differently.

The pinned [Zig linker](https://github.com/zwasm/zwasm/blob/1b638b7b067ae08f6ec25216f51e065cd29cf55b/src/zwasm/linker.zig#L853-L858)
uses the interpreter. A temporary experiment forcing JIT at that call site
failed to instantiate the Spark fixture. The pure JIT control has no imports.
Do not use its time to predict performance for a Spark app.

These executables expect trusted test fixtures with specific exports and
labels. They are development probes only. A shipping runner needs real
resource handling, UTF-16 conversion, trap reporting and native event dispatch.
