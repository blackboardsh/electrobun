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
