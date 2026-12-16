# Physics Playground · Spark

Drag one block and release to throw it. Cycle the drop interval to pause or
resume the dispenser. Change the size of new cubes, switch gravity on or off,
add a block or reset the pile.

Run `hutch run dev` to launch and `hutch run build` to package.

`main.ts` uses Thumper's raycaster and per-instance hit IDs to pick a block,
then drags it along a plane facing the camera. The simulation uses gravity,
oriented-box collisions, friction, bounce and approximate angular impulses.
It caps the pile at 18 cubes. The rabbit texture is generated in the app
and shared across the instanced geometry. Edit `view.html` and `style.css`
for the GPU UI controls.
