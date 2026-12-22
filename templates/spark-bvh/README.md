# BVH Ray Queries · Spark

Drag to rotate two shadow casters and trace 9,216 rays per frame on an M3 or newer Mac.

Run `hutch run dev` on macOS 14 or later. The template includes translated Metal shaders.
The app reports unsupported hardware when Metal ray queries are unavailable.

- `main.ts` builds one triangle mesh and moves two instances.
- `shadows.wgsl` traces one ray per floor tile toward the light and writes the tile's vertices.
- `shaders.ts` contains the translated shader used by Spark.

To change the shader, install Python 3 and regenerate the Metal source with Naga CLI 30.0.2.

```sh
cargo install naga-cli --version 30.0.2 --locked
python3 ray/compile.py shadows.wgsl --spark shaders.ts
```

The standalone Rust example is available as `rust-bvh`. Only run shaders you trust.
