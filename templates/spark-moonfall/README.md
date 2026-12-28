# Moonfall

Land the capsule at three lunar sites. Press anywhere in the scene to focus it and take control, or click **Launch** to start coasting. The first approach is lined up for you. Let the ship fall until the brake cue, then hold thrust to slow down. Release it before you start climbing.

| Control | Keyboard | Pointer or touch |
| --- | --- | --- |
| Thrust | Space or ↑ | Hold anywhere in the sky or on **Thrust** |
| Steer | ← or → | Drag from the press point or hold a side button |
| Reset this site | ↓ | **Reset** |
| Retry, move on or replay | Space after landing | Use the lower-right button |

Stay within **4 m/s descent**, **3 m/s sideways** and **10° tilt** when both feet touch the lit pad. Release the steering controls to level out. Countersteer to cancel sideways drift. Both the main engine and steering jets consume fuel.

## Remix the flight

Open `main.ts` and try these edits near the top. Rebuild after each change to see the difference.

- In the `DAWN SEA` row, change `padX: 10` to `padX: -24`. The pad moves 34 metres left. Steer left early to overcome your starting drift.
- Change `GRAVITY` from `2.4` to `1.2`, then click **Launch**. The capsule falls more slowly. Raise `ENGINE` to brake harder or `STEERING` to change horizontal speed faster.

Copy a row in `sites` to add a landing. Keep at least one row. `startX` and `padX` measure metres from the centre, and positive `drift` moves right. `fuel` gives seconds at full thrust. The pad `width` is in metres. The feet span 16 metres.

The simulation runs at 120 Hz with bounded catch-up after a stall. Thunder reuses one indexed quad and locally generated textures for the landscape, capsule and instruments.

For a local preview, run `hutch run dev`. Use `hutch run build` to package the game. Draw new parts in `artwork.ts` or customize the status strip in `view.html` and `style.css`.
