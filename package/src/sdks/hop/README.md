# Thunder and Thumper in Hop

Open [cube.ts](starter/cube.ts) to change the starter. Try changing the
dimensions passed to BoxGeometry or the six entries in material.faceColors.
The main module calls setup once and re-exports frame. The template positions
one GPU surface with `<gpuview id="scene"></gpuview>`. Its id is for layout.
No scene names are registered in the host.

## Thumper

`import * as THREE from "electrobun/thumper"` gives an AssemblyScript app
a small Three.js-inspired API. A Scene contains meshes. Each Mesh combines
indexed positions with a flat material and has scale, XYZ Euler rotation
in radians and translation. Each face color covers two consecutive triangles.
Set material.doubleSided to draw both sides. Thumper culls back faces by
default. Scene.background accepts an RGB integer, with -1 for no backdrop.
The camera looks down negative Z. The renderer transforms indexed positions
in Wasm and emits a single batch in clip space. The shipped module includes
only the library code reachable from the app. No npm packages are resolved.

## Thunder v1

For a raw triangle, add a gpuview and export this function from main.ts.

```ts
import { Frame } from "electrobun/thunder"

const batch = new Frame()
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  batch.vertex(0, 0.7, 0.5, 1, 0x52ebcd)
  batch.vertex(-0.7 / aspect, -0.7, 0.5, 1, 0xac8aff)
  batch.vertex(0.7 / aspect, -0.7, 0.5, 1, 0xff966c)
  batch.present()
}
```

The host passes elapsed seconds capped at 0.05, width divided by height,
accumulated drag deltas in logical pixels and the primary pointer state.
Browser ticks wait for the previous worker invocation. A headless app can
omit the frame export and all graphics imports.

`hop.submit(ptr: i32, vertexCount: i32)` consumes at most one contiguous
triangle list per tick. The address is four-byte aligned. Each vertex
contains seven little-endian finite f32 values, in order x, y, z, w, r, g, b.
Depth runs from zero to w. Colors are linear numeric channel values from
zero to one. The limit is 49,152 vertices in multiples of three. Each host
copies the bytes before returning, so the guest can immediately reuse them.
Metal command buffers retain submitted resources. WebGPU reuses a growing
vertex buffer and a size-dependent depth texture until the surface closes.

This version has a fixed opaque pipeline. Canvas 2D approximates occlusion
using triangle order and uses the first vertex color. Persistent mesh
handles, programmable shaders, textures and multiple app surfaces remain
future work. The Linux Vulkan and Windows D3D12 backends are experimental.
See [Thunder VM checks](../../hop/native/VM.md).
