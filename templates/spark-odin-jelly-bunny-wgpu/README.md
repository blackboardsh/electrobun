# Jelly Bunny · Spark

The Electrobun rabbit is a spring toy. Drag it and release to throw it. Drag the sky or use the arrow keys to turn the model. Jump with Space and reset with R. Switch between soft and firm springs or Earth and Moon gravity to change the rebound.

Run `hutch run dev` to launch and `hutch run build` to package.

## Remix the model

- In `artwork.ts`, the profiles trace `package/assets/electrobun-logo.svg` from the Electrobun repository. The separate rear ear, paw and tail preserve the gaps in the logo. Each row gives the two ends of a line across the outline and a depth radius. Edit the last value to inflate a section without changing its outline.
- `loft` connects elliptical rings into closed triangle meshes. `polish` bakes the reflections into vertex colors. Thunder uploads the meshes once and applies the directional light as they rotate.
- In `main.ts`, change the gravity, jump impulse or spring constants at the top. The body stretches around its feet, and the ears and tail have their own hinges.
- Edit the controls in `view.html` and the responsive layout in `style.css`.
