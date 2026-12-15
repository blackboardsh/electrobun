# Sky Hop · Hop

Collect twelve carrots, then land on the pink spring. Hold either side of the
scene to keep hopping in that direction. After focusing the scene, use the
arrow keys to move or press Space to hop. The on-screen buttons work too.

Run `hutch run dev` to play and `hutch run build` to package the app.

This Hop version of the platformer uses Thumper and Thunder. The rabbit,
carrots, floating platforms and layered mountain landscape are procedural
meshes. All scene code lives in `main.ts`. Adjust the platform heights in
`buildLevel()` or the jump arc in `frame()`. The controls and score use
Electrobun GPU UI in `view.html` and `style.css`.
