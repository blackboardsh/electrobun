# Spark AOT compiler

Hutch invokes this build helper for `build.spark.optimize: "releaseFast"`.
It runs on the developer's build machine and produces one stripped, native
library for a specific desktop target. Zig compiles the generated code with
explicit Wasm bounds and stack checks. Each guest gets a 256-page memory cap
for a standalone Spark main process or 4,096 pages for the Dash UI component.
The input Wasm is a build intermediate. The application only needs the
library and its matching native host at runtime.

Use this for a trusted application you are building. A compiled native guest
executes in the host process. The static runtime has no instruction fuel
meter. Keep untrusted modules in an isolated execution environment.

## Local use

Use the project's pinned Zig (0.17.1), a current Node, Bun or
Cottontail runtime, and `tar` on PATH. This example runs from this folder.

```sh
node compile.mjs --wasm path/to/main.wasm --target linux-arm64 \
  --out build/guest.so --zig /absolute/path/to/zig
```

Desktop targets are `macos-arm64`, `macos-x64`, `linux-arm64`, `linux-x64`,
`windows-arm64` and `windows-x64`. Use `--component` only for UI components
that cannot import the desktop APIs. The caller supplies the final library
name and signs the application after packaging.

## Statically linked Apple components

For iOS, compile a trusted component into a static archive and link it into
the application executable. Build a separate archive for each platform.

```sh
node compile.mjs --component --wasm path/to/dash.wasm \
  --target ios-arm64 --out build/iphoneos/guest.a
node compile.mjs --component --wasm path/to/dash.wasm \
  --target ios-simulator-arm64 --out build/iphonesimulator/guest.a
node compile.mjs --component --wasm path/to/dash.wasm \
  --target maccatalyst-arm64 --out build/maccatalyst/guest.a
```

The default minimum iOS version is 16.0. Set `IPHONEOS_DEPLOYMENT_TARGET`
to match the app. Zig uses its bundled Darwin headers to compile the guest.
The final app link and signing require Xcode and the target SDK. To test
the same static path on a Mac, use `--target macos-arm64 --component --static`
or substitute `macos-x64` on Intel. Desktop builds otherwise keep their
existing shared libraries.

Call `try Vm.initStatic(allocator)` from `aot/component_vm.zig`. Link a single
guest archive per executable. Each VM gets independent memory and state.
iOS excludes the dynamic loader and JIT. The app needs no guest Wasm file
or guest library at runtime.

## Download cache and offline builds

The first build downloads a SHA-256 pinned [WABT 1.0.42 release](https://github.com/WebAssembly/wabt/releases/tag/1.0.42).
Subsequent builds verify the cached archive before extracting it into a
fresh temporary directory. Set `SPARK_AOT_CACHE` to override
`~/.cache/electrobun/spark-aot`. For an offline build, provision the
matching Zig toolchain, devkit, and the following archives first.

| Build host | Required compiler and C runtime archive |
|---|---|
| Mac, either CPU | `wabt-1.0.42-macos-arm64.tar.gz` |
| Windows, either CPU | `wabt-1.0.42-windows-x64.tar.gz` |
| Linux arm64 | `wabt-1.0.42-linux-arm64.tar.gz` |
| Linux x64 | `wabt-1.0.42-linux-x64.tar.gz` |

Also cache `wabt-1.0.42-wasi.tar.gz` for Intel Mac builds and for machines
without the native translator's OpenSSL 3 runtime. The WASI translator uses
the C sources in the host archive. The compiler reserves extra stack pages
in the pinned WASI tool to handle large programs and verifies the resulting
tool digest. This change applies only to the build tool.

Set `DASH_RELEASE_OFFLINE=1` to prohibit downloads by this helper. Alternatively,
set `SPARK_WABT_ARCHIVE` or pass `--wabt` to specify the host archive path.
Setting `SPARK_WABT_WASI_ARCHIVE` to the pinned WASI archive explicitly selects
the portable translator. No installed wasm2c executable is required.

## Checks

```sh
node --test compile.test.mjs
SPARK_AOT_CROSS=1 node --test compile.test.mjs
SPARK_AOT_STATIC=1 node --test compile.test.mjs
node test-bridge.mjs
```

The second command checks binary architecture, guest identity, removal of
local symbols and absence of the original Wasm on all six desktop targets.
The third command uses the Mac command line tools to link all three Apple targets
as relocatable objects, check bridge symbols and run the static fixture on
macOS. The last command executes the desktop bridge on the current OS. Repeat with
`SPARK_WABT_WASI_ARCHIVE` set to cover the portable path.
