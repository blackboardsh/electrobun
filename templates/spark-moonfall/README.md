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

Run `hutch run dev` for a live preview and `hutch run build` for a packaged app.

- Edit `sites` in `main.ts` to change the initial position, drift, pad location, fuel and pad width. Distances use metres and fuel is measured in seconds of full thrust.
- Tune `GRAVITY` and `ENGINE` together. The brake cue uses the remaining stopping distance. The simulation advances at 120 Hz with bounded catch-up after a stall.
- Draw new parts in `artwork.ts`. The planet, craters, mountains and spacecraft are generated locally. Thunder reuses the textures and one indexed quad across frames.
- Customize the status strip in `view.html` and `style.css`.
