# Thunder and Thumper in Hop

Open [cube.ts](starter/cube.ts) to change the starter. Try changing the
dimensions passed to BoxGeometry or the six entries in material.faceColors.
The main module calls setup once and re-exports frame. The template positions
one GPU surface with `<gpuview id="scene"></gpuview>`. Its id is for layout.
No scene names are registered in the host.

## Thumper

Import `electrobun/thumper` to build a scene in AssemblyScript. The starter
uses `ThunderRenderer` to light the beveled cube and draw the same meshes
across frames. Use `Renderer` for simple solid triangles. Both render the scene into
the app's GPU view. See [the Thumper guide](THUMPER.md) for an interactive
torus knot, camera controls, picking, keyframes and GLB loading.

## Thunder v2

Use `IndexedGeometry` for meshes that survive across frames. This example
uploads one triangle on the first frame and draws it twice, with a different
tint and position per instance. Add `<gpuview id="scene"></gpuview>` and
export `frame` from your app.

```ts
import { IndexedGeometry, RenderPass, pointerX, pointerY } from "electrobun/thunder"

const pass = new RenderPass(0x14192b)
const vertices = new Float32Array(33)
const elements = new Uint32Array(3)
const mvp = new Float32Array(16)
const mesh = new IndexedGeometry(vertices, elements)

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  if (!mvp[15]) {
    const data: f32[] = [
      // x, y, z,       RGB,       normal,       UV
      -.26,-.3,.5,      1,1,1,     0,0,1,        0,1,
       .26,-.3,.5,      1,1,1,     0,0,1,        1,1,
       0,   .3,.5,      1,1,1,     0,0,1,       .5,0,
    ]
    for (let i = 0; i < data.length; i++) vertices[i] = data[i]
    elements[1] = 1
    elements[2] = 2
    mvp[5] = mvp[10] = mvp[15] = 1
  }
  mvp[0] = 1 / Mathf.max(1, aspect)
  mvp[12] = -.4 + .2 * pointerX()
  mvp[13] = .3 * pointerY()
  pass.draw(mesh, mvp, 0x8971ff)
  mvp[12] += .8
  pass.draw(mesh, mvp, 0x52ebcd)
  pass.present()
}
```

- The matrix is column-major and transforms model space to clip space.
  Depth ranges from zero to `w`. Front faces wind counterclockwise.
  Pass `true` for the fourth argument to draw both sides.
- `draw` snapshots its parameters. For directional lighting pass a column-major
  3×3 normal matrix and a nine-float light array containing the normalized
  direction toward the light, ambient RGB and directional RGB. These vectors
  use the same coordinate space. Omit the light for unlit color, or pass
  `true` for the final `showNormals` argument to visualize normals.
- `Texture(width, height, rgba)` takes an RGBA8 `Uint8Array`. UVs start at
  the top left. Sampling clamps to the edge and uses the nearest texel.
  The next two parameters after the texture are opacity (default 1) and
  transparency (default false). Set transparency to use texture alpha.
  Either transparency or opacity below 1 selects source-over blending with
  depth tests and no depth writes. Submit opaque objects first and transparent
  objects back to front.
- Each adjacent sequence of draws with matching mesh, texture, culling and
  blend state shares one hardware draw. Each object transfers 192 bytes per
  frame. The vertex, index and texture data are copied on first use. Call
  `dispose()` on the geometry and textures after their last `present()`.
  Drawing a disposed resource again uploads the current array contents.
  Avoid modifying or disposing a resource between `draw` and `present`.
- In `frame`, `pointerX()` and `pointerY()` return the last observed position,
  initially (0, 0). The view spans −1 to 1 with positive Y up. Captured drags
  can extend outside the view. Click the surface to focus it, then use
  `keyDown(Key.Left)`, `Key.Right`, `Key.Up`, `Key.Down` or `Key.Space`.
- The v2 CPU fallback uses a software depth buffer, perspective-correct
  interpolation and the same texture, lighting and alpha inputs. It skips
  triangles crossing the eye plane. For native testing set `HOP_FORCE_CPU=1`.

One surface accepts one `present()` per frame, using either v1 or v2.
V2 permits 1,024 resident resources totaling 32 MiB, 65,536 vertices and
393,216 indices per mesh, 2,048 × 2,048 texels per texture, and 1,024 draws
totaling 1,048,576 indices per frame. The guest's Wasm memory limit can
constrain the actual asset size further. Both pipelines use fixed shaders.
Custom shaders, compute, render targets and multisampling remain future work.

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
using triangle order and uses the first vertex color. Use v2 for retained
geometry, textures, lighting, transparency and a depth-tested CPU fallback.
See [Thunder VM checks](../../hop/native/VM.md).

## Virtual lists in Spark GPU UI

Keep the loaded records in a named list and use a dedicated viewport state.
Pass the scroll offset, viewport height, estimated row height and buffer in
logical pixels. The default renderer uses each record’s label or name. Pass a
function for custom controls. Give each row a stable key.

```ts
function renderItem(owner: State, item: State, index: i32): View {
  const id = item.get("id")
  return h("button", "result", item.get("name")).key(id)
    .on("click", "select", id)
    .on("resize", "rowSize", index.toString())
}

function results(state: State): View {
  const viewport = state.child("resultsViewport")
  const range = viewport.virtualList(state.rowCount("results"),
    viewport.num("top"), viewport.num("height", 400), 32, 160)
  return h("div").style("height:400px;overflow-y:auto")
    .on("layout", "scrollResults")
    .add(range.render(state, "results", renderItem))
}
```

For the layout event, save event.x as top and event.y as height. For variable
heights, call viewport.measureRow(I32.parseInt(event.arg), event.y) on rowSize.
Call viewport.resetRows() after reordering or replacing a dataset. Appending a
page preserves measurements. The range starts at start and ends before end.
Use end to request more data near the last loaded row. The component handles
rendering and spacing. The application owns paging and pending requests.

Only the buffered rows and total count are observed when rendering the range.
Reading the full rows array elsewhere in that view still observes the whole list.

## Experimental inline rays on macOS

[Thunder ray queries](../../hop/native/ray/README.md) expose instanced
triangles to application WGSL on M3 and newer Macs. Check
`RayScene.supported()` before use. The example includes a moving shadow
shader, a diagnostic readback fixture and a browser fallback.
