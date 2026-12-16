# Cloud Lab · Spark

An interactive port of [Lovis Odin’s Cloud Lab](https://github.com/lovisdotio/cloud-lab/tree/ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3). Open **Desktop → Clouds** in web Dash. The opening flight is Sun gate.

- **Orbit** (O) rotates around the formation. Drag to turn and scroll to move closer or farther away.
- **Sun** (L) places the light under the cursor. Right-drag or Option-drag also moves the light.
- **Fly** (G) restarts a guided flight. Drag to steer, use WASD to move and Q/E to descend or climb. Hold Shift for speed. Space pauses and R resets the camera.
- Choose a cloud family or lighting preset in the bottom bar. Click the seed or press N to shuffle. **Adjust** accepts an exact seed and controls the atmosphere, airflow and light.
- **Motion** offers six flights and a timeline. **Inspect** exposes seven rendering stages. Choose Composite to return to the finished image.

The AssemblyScript in `main.ts` reproduces the noise volume, voxelizes the ellipsoids and controls the camera and render passes. `artwork.ts` contains Cloud Lab’s GLSL, formation recipes, lighting, flight keys and MIT license. No network requests are needed for the scene.

The template requires Thunder’s WebGL 2 pass backend in the browser. Native Spark runners do not yet implement `spark.pass`.

To run the pixel comparisons, set `CLOUD_LAB` to the reference checkout and run `node templates/test-cloud-lab.mjs` from the Electrobun repository with Playwright available.
