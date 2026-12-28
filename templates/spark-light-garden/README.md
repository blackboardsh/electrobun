# Light Garden

Paint a night scene with light. Choose **Moon pond** for a lantern garden,
**Gates** to see light pass through gaps, or **Blank** to start from scratch.
Run `hutch run dev` to open the app locally and `hutch run build` to package it.

1. Drag with a color to add a light source. Two colors mix in the air between them.
2. Draw a **Wall** through the glow. Break a gap in the wall with **Erase**.
3. Paint **Mist** across the opening and switch the lighting off and on.
4. **Undo** removes one stroke. **Reset** and changing scenes clear the drawing
   and its history. The app keeps the last twelve strokes in memory.

## Make it yours

At the top of `main.ts`, change `MOON_X` from `155` to `203` and `GLOW`
from `1.0` to `1.5`. Run the app again. The crescent now hangs above
the pavilion, its reflection moves with it, and every light casts a brighter halo.

## How it works

`main.ts` paints a 256 × 256 material layer. Each group of 4 × 4 pixels
contributes emission and opacity to one cell of a 64 × 64 light field.
`artwork.ts` solves two-dimensional direct lighting with reciprocal
holographic radiance cascades. It works across several ticks and finishes
a whole field before showing the result. Drawing during the solve queues
the newest scene. When nothing changes the solver stays idle.

Thunder interpolates the light field across a mesh, then draws the detailed
artwork over it. Try adjusting the emitters in `collect()`, the exposure in
`shade()` or the shapes in `nightPond()`. The three scenes are drawn in code.

The solver follows the [HRC paper](https://arxiv.org/abs/2505.02041) and
[Orion Reed's interactive description of reciprocal HRC](https://orionreed.github.io/radiance/reciprocal-hrc/).
