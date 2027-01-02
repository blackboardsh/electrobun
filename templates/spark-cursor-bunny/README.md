# Cursor Bunny

A tiny rabbit follows your pointer, dashes to catch up and naps when you stop.

Run `hutch run dev` to launch. Run `hutch run build` to package the app.

Move your pointer to lead the rabbit. It hops to catch up, dashes across longer distances and falls asleep after five quiet seconds. Shake the pointer back and forth for a surprise.

The rabbit leaves your cursor visible and clicks pass through to the window underneath. A native build follows the desktop pointer. In Spark OS the rabbit stays inside the virtual desktop and rests when the pointer leaves.

## Tray controls

- **Pause following** parks the rabbit and stops reading pointer positions. Choose it again to resume.
- **Color** cycles through Snow, Honey, Lilac and Rose.
- **Size** cycles through Small, Medium and Large.
- **Quit Cursor Bunny** closes the companion.

## Packaging

The compact Thunder host supports this app's tray, pointer tracking and
transparent window. Hutch checks the compiled app on each build with
`build.spark.treeshake` enabled. For a standalone copy without an installer
or updater, choose a [portable release](https://docs.electrobun.dev/electrobun/guides/bundling-and-distribution/#portable-apps).

## Make it yours

In `main.ts`, edit `coats` and `names` together to add a new color. In `artwork.ts`, `paint()` draws the parts once and `pose()` animates them with Thunder. All artwork is generated locally. The app uses the current pointer position and display bounds. It does not read clicks, inspect other apps or save a movement history.
