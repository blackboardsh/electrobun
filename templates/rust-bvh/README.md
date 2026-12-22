# BVH Ray Inspector · Rust

Run `hutch run dev` with Rust and a native C++ toolchain installed.
Rays 1 and 2 hit at distance 2. Rays 0 and 3 miss. The window shows the backend
that completed the trace. Run the built main executable with `--check-rays`
for a headless correctness check.

`src/query.rs` uses the portable C API in `ray/bvh.h`. Cargo builds the same
implementation used by the Spark runner. Metal includes M1 and M2 Macs. Windows
uses DirectX 12 compute. Linux builds Vulkan support when the Vulkan development
headers are installed. Thunder falls back to CPU traversal automatically.

The webview only displays results. For custom inline Metal shaders see
`ray/thunder_ray.h` and `src/query.metal`. The portable example uses the
built-in kernels. To change them, edit `ray/batch.wgsl` (Metal) or
`ray/traversal.wgsl` (Vulkan and DirectX), then regenerate and rebuild.

```sh
cargo install naga-cli --version 30.0.2 --locked
python3 ray/generate.py
```
