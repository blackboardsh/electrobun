# Neon Fluid Lab · Spark

Drag to paint RGB dye, stir a vortex, add heat or erase the flow. Cycle the palette and adjust hue, brush radius, force, swirl, viscosity and fade.

**Auto 24+** adjusts the simulation grid to target at least 24 frames per second. It lowers resolution when frames run slowly and waits for sustained headroom before raising it. Performance depends on the device and renderer.

Drag **Resolution** to choose a fixed level, even while paused. The dimensions show the current grid, which follows the canvas shape. Adjusting the grid preserves your ink. Select **Auto 24+** to resume adaptation. **Reset** restarts the flow and keeps your resolution mode.

Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.
