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

## Package with the local Hutch branch

Build Hutch in the hutch-unkernal checkout using its patched Zig toolchain
with `zig build -Doptimize=ReleaseSmall`. After the host build above, run

```sh
export HUTCH_BIN=/absolute/path/to/hutch-unkernal/zig-out/bin
./package.sh "$WORK/main.wasm"
```

The last line gives the app path. Run its `Contents/MacOS/launcher --smoke`
for the end-to-end check. The fixture uses a private copy of the cached
macOS ARM64 2.0.8-beta.17 devkit and Bun 1.4.4 for Hutch build helpers.
The script adds the new launcher, runner and native libraries only in that
copy. Each invocation creates a fresh project under WORK. Use a local APFS
volume for the clone operations. No release credentials are needed.

Hutch copies the compiled entrypoint and its three sibling resources into
Resources. The launcher selects hop from build.json, passes main.wasm and
forwards application arguments. The devkit provides the target executable.
