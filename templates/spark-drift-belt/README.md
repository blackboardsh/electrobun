# Drift Belt · Spark

Break every rock to clear the wave. The ship, bolts and rocks all wrap around the edges of the arena.

- **Mouse or touch.** Tap a rock to shoot. Hold to aim and fire continuously. Aim farther from the ship to pull it forward.
- **Keyboard.** Press **Space** to launch and fire. Use **← →** to turn, **↑** to thrust and **↓** to brake. **W A S D** work too. Release thrust to coast. Bolts carry your momentum, so lead moving targets as you drift.
- **Pause** stops the action. Use **Restart** or **R** for a fresh run. After losing your ship, release and press again to replay.

Large rocks split into two medium rocks, each of which splits into two small ones. Large, medium and small hits earn 100, 150 and 250 points respectively. Each collision costs one of three hull segments and gives you two seconds of protection. Clearing a wave repairs one segment. Your best score lasts until you close the app.

Run `hutch run dev` to play or `hutch run build` to package the desktop app.

## Make it yours

Open `main.ts` and try an edit, then run the game again.

- **Add a rock.** Remove the `//` before `openingRock(0.90, 0.68, LARGE, 55)` in `firstWave()`. A seventh rock appears on the lower right before launch.
- **Boost the engine.** Change `THRUST` from `365` to `730` to double acceleration. Set `DRIFT_DRAG` to zero to coast indefinitely with the keys released, raise `TURN` for tighter turns or lower `FIRE_DELAY` for faster shots.
- **Recolor the sparks.** Edit the hex colors `ION`, `ROSE` and `GOLD`. The opening screen previews the effect.

Each `openingRock(x, y, size, speed, offset)` places a rock in the first wave. Coordinates run from 0 to 1 across and down the arena. Pick `SMALL`, `MEDIUM` or `LARGE` and a speed in world units per second. The short side of the arena spans 560 units. Omit the offset to send the rock toward the ship, or add a turn in radians. The ship starts facing the first rock.

The first wave accepts up to 24 rocks. An empty layout advances to wave two after launch. Edit `nextWave()` to change how later waves grow. The simulation advances at 120 steps per second with a cap on catch-up after stalls.

## Draw your own rocks

In `artwork.ts`, each row of `edges` is a list of x,y points on a 180 × 180 grid. Repeat the first point at the end to close the outline. The matching row of `facets` adds interior lines. Insert `-1,0` to lift the pen between strokes.

Thunder caches the drawings as textures and reuses one quad. The desktop guest builds the rock variations over its first few frames. The controls live in `view.html` and `style.css`.
