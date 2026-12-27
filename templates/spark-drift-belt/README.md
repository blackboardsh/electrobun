# Drift Belt · Spark

Break every rock to clear the wave. Your ship, shots and rocks all wrap around the edges of the arena.

- Hold anywhere in the scene to launch, aim and fire. Aim farther away to pull the ship forward.
- With the scene focused, use **← →** to turn, **↑** to thrust, **↓** to brake and **Space** to fire. Release thrust to coast.
- Use **Pause** to stop the action and **Restart** for a fresh run. After losing your ship, release and hold again to replay.

Large rocks split into two smaller ones. Each collision costs one of three hull segments and gives you two seconds of protection. Clearing a wave repairs one segment. Your best score lasts until you close the app.

Run `hutch run dev` to play or `hutch run build` to package the desktop app.

## Make it yours

Start in `main.ts`. Tune `THRUST`, `TURN` and `FIRE_DELAY` to change how the ship handles. Edit `openingRock()` calls in `setup()` to rearrange the first wave, or change `nextWave()` to adjust the difficulty curve. The simulation advances at 120 steps per second with a cap on catch-up after stalls.

`artwork.ts` paints the sky, planets, ship, ore and lettering in AssemblyScript. Thunder keeps these textures and a single quad on the GPU. The desktop build spreads the heavier paintings over its first few frames to stay within the interpreter's instruction budget. The controls live in `view.html` and `style.css`.
