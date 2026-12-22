# BVH Ray Inspector · Rust

Inspect four Metal ray queries against a single triangle on an M3 or newer Mac.

Run `hutch run dev` with Rust and Xcode Command Line Tools on macOS 14 or later.
Rays 1 and 2 hit at distance 2. Rays 0 and 3 miss. Unsupported hosts show a message.

`src/query.rs` calls Thunder's C interface. The published template includes the
same Metal bridge as the Spark runner in `ray/`. Cargo builds it through
`build.rs`. The system webview displays the result and does no ray tracing.
Only load trusted native shaders.

To change the shader, install Python 3 and regenerate the included Metal file.

```sh
cargo install naga-cli --version 30.0.2 --locked
python3 ray/compile.py ray/query.wgsl --metal src/query.metal
```
