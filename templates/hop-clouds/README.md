# Clouds · Hop

A port of [Cloud Lab’s Sun gate example](https://github.com/lovisdotio/cloud-lab/blob/ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3/examples/index.html) by Lovis Odin. Open **Desktop → Clouds** in web Dash. Pause switches to a higher quality still. Fly resumes the 54-second camera path.

The AssemblyScript in `main.ts` reproduces Cloud Lab’s noise volume and voxelizes the seed 18 cumulus formation. Thunder runs four GLSL passes for structure, sunlight, integration and the lens. `artwork.ts` contains the original shaders, ellipsoids and MIT license. The app requires no network requests.

This example currently requires Thunder’s WebGL 2 pass backend in the browser. Native Hop runners do not yet support the `hop.pass` import.

To compare with upstream, set `CLOUD_LAB` to the reference checkout and run `node templates/test-cloud-lab.mjs` from the Electrobun repository with Playwright available.
