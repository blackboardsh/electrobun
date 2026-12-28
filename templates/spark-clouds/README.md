# Cloud Lab · Spark

Fly through Lovis Odin’s Cloud Lab and change the light, wind and cloud formations as you go.

An interactive port of [Lovis Odin’s Cloud Lab](https://github.com/lovisdotio/cloud-lab/tree/ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3). Open **Desktop → Clouds** in web Dash. The opening flight is Sun gate.

- **Orbit** (O) rotates around the formation. Drag to turn and scroll to move closer or farther away.
- **Sun** (L) places the light under the cursor. Right-drag or Option-drag also moves the light.
- **Fly** (G) restarts a guided flight. Drag to steer, use WASD to move and Q/E to descend or climb. Hold Shift for speed. Space pauses and R resets the camera.
- Choose a cloud family or lighting preset in the bottom bar. Click the seed or press N to shuffle. **Adjust** accepts an exact seed and controls the atmosphere, airflow and light.
- **Motion** offers six flights and a timeline. **Inspect** exposes seven rendering stages. Choose Composite to return to the finished image.

The AssemblyScript in `main.ts` reproduces the noise volume, voxelizes the ellipsoids and controls the camera and render passes. `artwork.ts` contains Cloud Lab’s GLSL, formation recipes, lighting, flight keys and MIT license. No network requests are needed for the scene.

## Native shaders

Spark OS uses the GLSL ES in `artwork.ts`. Native builds define `SPARK_NATIVE`.
The same native Wasm module selects a shader at runtime from `shaders.ts`.

| Platform | Shader | Backend |
| --- | --- | --- |
| macOS | Metal shading language | Metal |
| Windows | HLSL | D3D11On12 on the D3D12 queue |
| Linux | SPIR-V | Vulkan 1.1 |

After changing GLSL, run `node generate-shaders.mjs` in this directory. Install
glslang, SPIRV-Tools and SPIRV-Cross for regeneration. Commit the generated
`shaders.ts` so app builds need none of those tools. From the Electrobun root,
run `node templates/test-hop.mjs clouds` to check the shader packages and
the generated cloud formation. Test rendering on the target devices too.

To run the pixel comparisons, set `CLOUD_LAB` to the reference checkout and run `node templates/test-cloud-lab.mjs` from the Electrobun repository with Playwright available.
