# Hello Hop on macOS ARM64

This development bundle launches a Zig main process directly. It loads
Resources/main.wasm using zwasm, registers the Hop imports and binds guest
exports to the Electrobun GPU UI template. HTML and CSS are runtime resources.
The desktop renderer uses Dawn. There is no browser, Bun or compiler in the app.

Run from this directory with the Electrobun macOS ARM64 vendor dependencies,
Xcode command line tools, Git and the local Dash compiler on port 48175.

```sh
export VENDORS=/absolute/path/to/electrobun/package/vendors
export ZIG="$VENDORS/zig/zig"
export WORK="$(mktemp -d)"
curl --fail --data-binary @../../sdks/hop/starter/main.ts \
  http://127.0.0.1:48175/compile -o "$WORK/main.wasm"
./build.sh "$WORK/main.wasm"
"$WORK/Hello Hop.app/Contents/MacOS/hop" --smoke
open "$WORK/Hello Hop.app"
```

Use a dedicated WORK directory. The script stages source and builds there.
Another option is to pass hello.wasm from the sibling probe. The smoke test
requires a graphical session. It simulates pointer input in the GPU UI tree,
checks reactive text, calls the tray handlers, verifies the checked menu
model and dark class, and exits. It does not drive the macOS menu bar.

This prototype assumes the trusted starter contract, a single window and one
tray. Its resources and VM live for the life of the process. The two embedded
surfaces are still pending. This script bypasses Hutch and the usual launcher
until Hop main-process support lands. There is no distribution signing.
