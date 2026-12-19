# Static Spark web export

From the Electrobun repo, with the browser kit built in package/dist/api/hop
(or SPARK_BROWSER_OUT set to the kit directory), run

```sh
node package/src/mobile/build.mjs web templates/spark-mobile/main.ts \
  templates/spark-mobile/view.html ./out/web Spark dev.example.spark 1.0.0
python3 -m http.server --directory ./out/web 8080 --bind 127.0.0.1
```

Serve index.html and LICENSE-Roboto.txt together. Enable gzip or Brotli on your
host. The page embeds the compiled app, Spark worker, GPU UI, shader and font.
The compiler stays on the build machine. Test on HTTPS or loopback for WebGPU.
The renderer can fall back to the CPU.

This experimental target shares the mobile single-surface runtime. Use GPU UI
with a sibling style.css. No desktop shell, native bridge, window manager,
embedded browser or Dash session is included. Files are temporary for the page
lifetime. Sharing depends on browser support and user activation. HTTPS requests
obey browser CORS. Only publish trusted builds on your origin.

## Render native HTML

Add a final renderer option to use normal browser controls and CSS with
the same Spark main process.

```sh
node package/src/mobile/build.mjs web templates/spark-mobile-notes/main.ts \
  templates/spark-mobile-notes/view.html ./out/notes Notes dev.example.notes \
  1.0.0 '{"renderer":"dom"}'
```

The exported page contains the app WASM, the guest worker and a small DOM
binding adapter. It skips the Zig UI binary, canvas, bundled font and shader.
For forms and text this gives you normal browser selection, accessibility,
IME, zoom, responsive CSS and developer tools. Browser defaults and fonts
can change the layout.

This adapter handles named text signals, class toggles, a subset of attribute
and event bindings, and reading and setting controls by ID. Use the GPU
renderer for a GPU view or exact GPU UI layout. This is an experimental
subset of the template language. It does not compile arbitrary Warren JSX,
run a native webview, or emulate desktop services. Both exports use trusted
template source and keep the app's executable logic in a WASM worker.
