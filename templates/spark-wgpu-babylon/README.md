# Sky Hop · Spark

Collect twelve carrots, then land on the pink spring. Focus the scene and use the arrow keys to walk. Press Space or Up to jump. Steer in midair to land on the next island. The on-screen buttons work too.

Run `hutch run dev` to play and `hutch run build` to package the app.

This Spark version of the platformer uses Thumper and Thunder. The rabbit,
carrots, floating platforms and layered mountain landscape are procedural
meshes. All scene code lives in `main.ts`. Adjust the platform heights in
`buildLevel()` or the jump arc in `frame()`. The controls and score use
Electrobun GPU UI in `view.html` and `style.css`.
