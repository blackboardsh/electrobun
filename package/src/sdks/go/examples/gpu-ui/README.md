# Native template smoke test

Build a fresh Electrobun UI library alongside Core, NativeWrapper and Dawn
in a local, disposable application bundle with both preloads. From the Go SDK
root run `go build -o "$BUNDLE/Contents/MacOS/main" ./examples/gpu-ui` for a Mac
bundle. Launch the resulting executable. It opens a window, verifies layout,
pointer dispatch, reactive repaint and text input, and positions a sandboxed
system webview over the template slot before closing.

The document owns its UI state. The app retains ownership of the WGPU view,
webview and window. Call `Dispatch()` in your event loop to run Go handlers.
Use `PositionWebview` after layout changes, passing the masks JSON for any
overlapping GPU UI elements. Close the document before removing its view.

For the no-window integration tests, export `ELECTROBUN_UI_TEST_LIB` with
the absolute path of the freshly built Electrobun UI library. Run
`go test ./...`, `cargo test` and `odin test .` in the respective SDK roots.
Rust and Odin associate each handler name with a nonzero application token
and return it from `poll_action` or `gpuUIPollAction`. The token API queues
up to 4096 activations per document. It carries no event payload. Read
current field values directly from the document.
