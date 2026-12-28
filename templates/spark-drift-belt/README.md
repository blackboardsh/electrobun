# Drift Belt · Spark

Break every rock to clear the wave. Your ship, shots and rocks all wrap around the edges of the arena.

- Hold anywhere in the scene to launch, aim and fire. Aim farther away to pull the ship forward.
- With the scene focused, use **← →** to turn, **↑** to thrust, **↓** to brake and **Space** to fire. Release thrust to coast.
- Use **Pause** to stop the action and **Restart** for a fresh run. After losing your ship, release and hold again to replay.

Large rocks split into two smaller ones. Each collision costs one of three hull segments and gives you two seconds of protection. Clearing a wave repairs one segment. Your best score lasts until you close the app.

Run `hutch run dev` to play or `hutch run build` to package the desktop app.

## Make it yours

Open `main.ts` and try either edit near the top. Run the game again to see the change.

- **Add a rock.** Remove the `//` before `openingRock(0.90, 0.68, LARGE, 55)` in `firstWave()`. A seventh rock appears on the lower right before launch.
- **Boost the engine.** Change `THRUST` from `365` to `730` to double acceleration. Lower `DRIFT_DRAG` for a longer glide, raise `TURN` for tighter turns or lower `FIRE_DELAY` for faster shots.

Each `openingRock(x, y, size, speed, offset)` places a rock in the first wave. Coordinates run from 0 to 1 across and down the arena. Pick `SMALL`, `MEDIUM` or `LARGE` and a speed in world units per second. The short side of the arena spans 560 units. Omit the offset to send the rock toward the ship, or add a turn in radians. The ship starts facing the first rock.

The first wave accepts up to 24 rocks. An empty layout advances to wave two after launch. Edit `nextWave()` to change how later waves grow. The simulation advances at 120 steps per second with a cap on catch-up after stalls.

`artwork.ts` paints the sky, planets, ship, ore and lettering in AssemblyScript. Thunder keeps these textures and a single quad on the GPU. The desktop build spreads the heavier paintings over its first few frames to stay within the interpreter's instruction budget. The controls live in `view.html` and `style.css`.
