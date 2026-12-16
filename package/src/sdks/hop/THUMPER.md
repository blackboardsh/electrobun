# Thumper for Spark

Thumper is a Three.js-inspired AssemblyScript library. Import it from
`electrobun/thumper`. The Spark compiler includes reachable SDK code in your
app's Wasm. It does not load npm packages at runtime.

## Render a scene

To try this in Hello Spark, replace `cube.ts` with the following code. Keep
the existing `<gpuview id="scene"></gpuview>` and the frame export in
`main.ts`.

```ts
import * as THREE from "electrobun/thumper"

const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(45, 1, .1, 100)
const renderer = new THREE.ThunderRenderer()
const controls = new THREE.OrbitControls(camera)
const shape = new THREE.TorusKnotGeometry(1, .25, 96, 12)
const knot = new THREE.Mesh(shape, new THREE.MeshLambertMaterial(0x51d7bb))

export function setup(): void {
  scene.background = 0x251e45
  scene.add(knot)
  scene.add(new THREE.AmbientLight(0xffffff, .3))
  const sun = new THREE.DirectionalLight(0xffeed2, .85)
  sun.position.set(2, 3, 5)
  scene.add(sun)
  camera.position.z = 6
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  controls.rotate(dx, dy).update()
  if (!pressed) knot.rotation.y += dt * .45
  renderer.render(scene, camera)
}
```

`ThunderRenderer` and its alias `WebGPURenderer` work on desktop and in
the browser. Both use the same indexed Thunder API. The original `Renderer`
still emits one clip-space triangle batch with solid colors. It supports
`material.faceColors` for pairs of triangles in the original cube. Prefer
`ThunderRenderer` for lighting, transparency, textures and instancing.
To color a retained cube, call `boxGeometry.setFaceColors(colors)` with six
hex values in –Z, +Z, –X, +X, –Y, +Y order and use a white material.

## Scene and camera

- `Scene`, `Group`, `Mesh`, cameras and lights inherit `Object3D`. An object
  has one parent. Calling `add(child)` moves it from its previous parent.
  Use `remove`, `removeFromParent`, `clear`, `getObjectByName` and `traverse`
  to manage the tree. `visible = false` hides an entire subtree. The camera
  and each object also have independent `layers`.
- Position and scale are `Vector3`. Rotation uses intrinsic XYZ Euler angles
  in radians or a unit quaternion. For manual matrices, disable
  `matrixAutoUpdate`. Call `updateMatrixWorld()` on the root to refresh the
  entire hierarchy before reading world matrices directly.
- Matrix elements are column-major `Float32Array` values. `Vector3.project`
  returns normalized coordinates with depth in [0, 1]. Both cameras look
  down –Z and support `lookAt(target)`. `PerspectiveCamera` uses degrees for
  vertical field of view. `OrthographicCamera` takes left, right, top, bottom,
  near and far planes. Projection matrices update on render.
- `OrbitControls` accepts drag deltas in logical pixels, pan offsets in world
  units and a dolly distance multiplier. Use an unparented Y-up camera.
- `Raycaster.setFromCamera(coords, camera)` takes a `Vector2` in normalized
  device coordinates, with (–1, +1) at the upper left. `intersectObject`
  and `intersectObjects` return nearest-first triangle hits. Each hit has
  `point`, `distance`, `object`, `faceIndex`, optional `uv` and `instanceId`
  (–1 for an ordinary mesh). The raycaster has its own layer mask.

## Geometry and materials

The built-in geometries cover box, plane, sphere, cylinder, cone, torus,
ring, circle, lathe, capsule, torus knot, tetrahedron, octahedron and
icosahedron. `PolyhedronGeometry` accepts XYZ triples and triangle indices.
Each detail level recursively divides every triangle into four.

For custom meshes, fill `BufferGeometry.positions`, `indices`, `normals`,
`uvs` and `colors` directly or use `setAttribute` with a `BufferAttribute`
or `Float32BufferAttribute`. Supported names are `position`, `normal`, `uv`
and `color`. Attribute setters copy their input. Omit indices for triangle
lists. The renderer computes missing vertex normals. Set `needsUpdate = true`
after editing arrays directly and call `computeVertexNormals()` if the
surface shape changed. A mesh can disable sphere culling with
`frustumCulled = false`.

- Material constructors take an RGB integer. `MeshBasicMaterial` is unlit.
  `MeshLambertMaterial` uses any number of ambient lights and at most one
  directional light. Light direction runs from `light.target` toward
  `light.position`. Positioning a directional light at the camera works
  well for a simple object viewer. `MeshNormalMaterial` visualizes view-space
  normals. Numeric colors map directly to RGB channels without automatic
  color-space conversion.
- Assign `material.map = new THREE.DataTexture(width, height, bytes)` with a
  row-major RGBA8 `Uint8Array`. The UV origin is the top left. Sampling uses
  nearest texels. Use `doubleSided` for thin sheets. Mirrored transforms also
  disable back-face culling.
- `opacity` below one or `transparent = true` enables source-over blending.
  Transparent meshes and instances are sorted by projected bounding-sphere
  center after the opaque pass. This cannot resolve every intersection
  between transparent triangles.
- `InstancedMesh(geometry, material, capacity)` stores a local matrix and a
  color multiplier for each instance. Update them with `setMatrixAt` and
  `setColorAt`. Set `count` to draw fewer instances. Consecutive compatible
  draws can be batched by the backend. `renderer.info.calls` counts submitted
  records before backend batching. `renderer.info.triangles` counts submitted
  triangles.
- Geometry and texture uploads happen on first draw. Call `geometry.dispose()`
  and `texture.dispose()` after the last use of a shared resource. Removing a
  mesh does not invalidate resources used by other meshes. Drawing a disposed
  resource uploads it again. Thunder limits apply, including 65,536 vertices
  per geometry, 2,048 pixels per texture dimension and 1,024 draw records
  per frame. Guest Wasm memory can impose tighter limits.

## Animation

```ts
const tracks: THREE.KeyframeTrack[] = [
  new THREE.VectorKeyframeTrack(".position", [0, 1, 2], [0, 0, 0, 0, 1, 0, 0, 0, 0]),
  new THREE.NumberKeyframeTrack(".rotation[y]", [0, 2], [0, 6.283185]),
]
const clip = new THREE.AnimationClip("bounce", -1, tracks)
const mixer = new THREE.AnimationMixer(knot)
```

Call `mixer.clipAction(clip).play()` at setup and `mixer.update(dt)` before
rendering. A negative clip duration selects the longest track. Times are
strictly increasing seconds. Use `.property` for the mixer root and
`name.property` for a named descendant. Vector and number tracks linearly
interpolate position, scale or rotation. `QuaternionKeyframeTrack` uses
spherical interpolation of XYZW values for `.quaternion`. Actions support
`loop`, `paused`, `timeScale`, `play`, `reset` and `stop`. When actions
write the same property, the last active action wins. Cross-fading and
skinning are outside this implementation.

## Import static GLB geometry

In a native Spark project, add a copy mapping under `build` in
`electrobun.config.ts`.

```ts
copy: { "models/rabbit.glb": "assets/rabbit.glb" }
```

Then call `addModel(scene)` once during setup. The native `asset` binding
uses paths relative to `assets/`. In a browser, pass an in-memory
`Uint8Array` directly to `parse` and omit the native import.

```ts
import { asset } from "electrobun"
import * as THREE from "electrobun/thumper"

export function addModel(scene: THREE.Scene): bool {
  const bytes = asset("rabbit.glb")
  const model = new THREE.GLTFLoader().parse(bytes)
  if (!model) return false
  scene.add(model.scene)
  return true
}
```

The parser takes bytes already in the guest. It never fetches URLs or
opens files. It accepts GLB 2.0 with one embedded binary buffer, uncompressed
triangles, optional indices, positions, normals, UV0, vertex RGB, node
transforms and material base colors. Repeated mesh references share
geometry and materials. It returns the default scene or null on unsupported
inputs such as sparse accessors, external buffers or required extensions.
Images, glTF animation channels, skinning, morph targets, cameras and PBR
parameters are ignored. Supply texture bytes separately if needed.

Use small assets. Bounds include 8 MiB per input, 256 KiB of manifest text,
32,768 total vertices, 98,304 total indices and 1,024 nodes. The parser
also limits nesting and metadata complexity. The input, decoded attribute
arrays and retained upload buffers all share the guest's memory budget.

## Check behavior

From the Electrobun repository root, run `node package/src/browser/hop/test-thumper.mjs`
after installing the browser Spark dependencies. Append `--three` to compare
the Wasm world, view, normal and projection matrices against the installed
Three.js version in `kitchen`. The test harness uses the actual Spark compiler,
guest boundary and CPU rasterizer.
