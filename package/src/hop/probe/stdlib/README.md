# Spark standard library experiment

Run `sh bench.sh node bun` with the repository Zig toolchain, rustc with
`wasm32-unknown-unknown`, and the browser Spark compiler dependencies installed.
Use ZIG and RUSTC to select specific compiler paths.

Search counts file paths matching a three-letter ASCII subsequence.
Blend folds packed words from the same bytes using a per-channel average.
The bridge case imports Zig's two-integer mix function into AssemblyScript.
Bulk forwards the call to Zig once using a pointer into a preloaded copy in
Zig's memory. Neither includes copying data across instances during timing.

The harness checks matching results on 100 inputs before timing, rotates
measurement order and reports 40 calls per sample. These are warm,
allocation-free kernels. They exclude GC, rendering, host RPC, startup,
and the native Spark runtime. Compare within one engine and machine.
