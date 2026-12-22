# BVH Ray Queries · Spark

Drag to rotate two shadow casters. Run `hutch run dev` with a desktop Thunder build.
Metal ray tracing on macOS 14+ (including M1 and M2) uses an inline shader for
9,216 tiles. When inline queries are unavailable the example uses 7,056 tiles
and RayBatch. Thunder automatically tries Metal, Vulkan or DirectX 12 on the
respective platforms, then CPU traversal. Check batch.backend() after tracing
if you want to adapt the workload. Custom Metal shader edits apply only to
the inline path. Keep the portable lighting in prepareRays and drawTiles in sync.

- `main.ts` builds one triangle mesh and moves two instances.
- `shadows.wgsl` traces one ray per floor tile toward the light and writes the tile's vertices.
- `shaders.ts` contains the translated shader used by Spark.

To change the shader, install Python 3 and regenerate the Metal source with Naga CLI 30.0.2.

```sh
cargo install naga-cli --version 30.0.2 --locked
python3 ray/compile.py shadows.wgsl --spark shaders.ts
```

The standalone Rust example is available as `rust-bvh`. Only run shaders you trust.
