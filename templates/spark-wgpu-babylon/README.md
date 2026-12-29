# Sky Hop · Spark

Run through Windmill Valley, collect 100 coins and bounce off mischievous sprouts. Jump from the bricks and grass platforms to reach five high ledges with three coins each.

Use **← →** or **A D** to steer and **Space**, **↑** or **W** to jump. Tap for a short hop or hold to clear a gap. Click and hold to leap toward either side of the scene. The buttons work too.

Break bricks from below and hit the gold blocks for extra coins. The first flag saves your place for the round. The second ends the run. **R** starts over.

## Make it yours

- In a Remix, open `main.ts`, set `GRAVITY` to `360` and press Run. Hold Space to see how much higher the bunny jumps. For local development, run `hutch run dev`.
- In `firstHill()`, change `"#*#"` to `"** **"` to add two pairs of gifts with a gap in the middle. Each character moves one 16-pixel tile to the right. A hash makes a brick, an asterisk hides a coin, and a space leaves a gap. The rest of the map is in `level()`.
- `VIEW_HEIGHT` sets how much of the valley fits on a wide screen. `VIEW_COLUMNS` sets the target number of visible tiles on narrow screens. Increase either to zoom out without changing the jumps.
- `move()` integrates a fixed 120 Hz simulation with buffered input, a brief grace period off ledges and different collision rules for walls and grass.
- Edit a few characters in `artwork.ts` to redraw the hero, or change the palette to set the whole valley at dusk. Thunder keeps the textures and draws the same quad at each sprite's position.
- Run `hutch run build` to package the app.
