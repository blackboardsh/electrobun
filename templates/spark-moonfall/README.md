# Moonfall

Land the capsule at three lunar sites. Press anywhere in the scene to focus it and take control, or click **Launch** to start coasting. The first approach is lined up for you. Let the ship fall until **BRAKE**, then hold thrust until **RELEASE**. Watch for a second brake cue if you started early.

| Control | Keyboard | Pointer or touch |
| --- | --- | --- |
| Thrust | Space or ↑ | Hold anywhere in the sky or on **Thrust** |
| Steer | ← or → | Drag from the press point or hold a side button |
| Reset this site | ↓ or R | **Reset** |
| Retry, move on or replay | Space after landing | Tap the scene or the lower-right button |

Stay within **4 m/s descent**, **3 m/s sideways** and **10° tilt** when both feet touch the lit pad. Release the steering controls to level out. The dashed line marks the ground beneath you. Steer against the arrow beside the cabin to cancel sideways drift. Both the main engine and steering jets consume fuel.

Each site is worth up to 1,000 points. Earn 100 for landing, up to 400 for centering the ship, 300 for gentle contact and 200 for fuel saved. Advancing banks the points. Replay starts a fresh mission.

## Remix the flight

Open `main.ts` and try these edits near the top. Rebuild after each change to see the difference.

- In the `DAWN SEA` row, change `padX: 10` to `padX: -24`. The pad moves 34 metres left. Steer left early to overcome your starting drift.
- Change `GRAVITY` from `2.4` to `1.2`, then click **Launch**. The capsule falls more slowly. Raise `ENGINE` to brake harder or `STEERING` to change horizontal speed faster.

Copy a row in `sites` to add a landing. Keep at least one row. `startX` and `padX` measure metres from the centre, and positive `drift` moves right. `fuel` gives seconds at full thrust. The pad `width` is in metres. The feet span 16 metres.

The simulation runs at 120 Hz with bounded catch-up after a stall. Thunder draws the landscape, capsule and instruments with reusable line meshes. Reduced motion keeps the camera steady and turns off particle bursts.

For a local preview, run `hutch run dev`. Use `hutch run build` to package the game. Draw new parts in `artwork.ts` or customize the status strip in `view.html` and `style.css`.
