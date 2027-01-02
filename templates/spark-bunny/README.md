# Bunny · Spark

Move the pointer around the floating Electrobun logo. Drag to reposition it on the virtual desktop.

Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.

## Packaging

`build.spark.treeshake` lets Hutch select the compact Thunder host for this
single scene. Adding UI alongside the scene switches to the full host on
the next build. For a native guest, set `build.spark.optimize` to
`"releaseFast"`. [Compare the bundle layouts](https://docs.electrobun.dev/electrobun/guides/spark-bundling/#native-host-selection).
