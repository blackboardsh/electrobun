#!/bin/bash
# Package a precompiled starter with a private, locally built Hutch devkit.
set -eu
: "${WORK:?Use the same scratch directory as build.sh}"
: "${HUTCH_BIN:?Absolute path to the local Hutch zig-out/bin}"
wasm=$(realpath "${1:?Pass the path to the compiled starter Wasm}")
here=$(cd "$(dirname "$0")" && pwd)
host="$WORK/Hello Spark.app/Contents/MacOS"
test -x "$host/hop"
cache="${HUTCH_HOME:-$HOME/.hutch}"
export HUTCH_RUNTIME=bun
bun_version=$("$HUTCH_BIN/hutch-engine" -p 'process.versions.bun')
[[ "$bun_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
stage=$(mktemp -d "$WORK/package.XXXXXX")
export HUTCH_HOME="$stage/home"
export HUTCH_ENGINE_BINARY="$HUTCH_BIN/hutch-engine"
export HUTCH_ELECTROBUN_DEVKIT_ROOT="$stage/devkit"
mkdir -p "$HUTCH_HOME/toolchains/bun" "$stage/app/src/hop"
# Clone files on APFS. Do not link into the shared installation.
# A matching system Bun can also satisfy the helper without a cached copy.
if test -d "$cache/toolchains/bun/$bun_version"; then
  cp -Rc "$cache/toolchains/bun/$bun_version" "$HUTCH_HOME/toolchains/bun/"
fi
cp -Rc "$cache/releases/electrobun/2.0.8-beta.17/macos-arm64" "$stage/devkit"
cp "$WORK/launcher/bin/launcher" "$host/"* "$stage/devkit/"
# Use the standalone runner, before the direct fixture sealed it as its main executable.
cp "$WORK/zig-out/bin/hop" "$WORK/zig-out/bin/hop-ui" "$WORK/hop-compiler.mjs" "$stage/devkit/"
cd "$stage/app"
cp "$here"/fixture/*.ts .
cp -R "$WORK/Hop.iconset" .
cp "$here"/../../sdks/hop/starter/{view.html,style.css,icon.png} src/hop/
cp "$wasm" src/hop/main.wasm
"$HUTCH_BIN/hutch" electrobun build --env=dev
app="$PWD/build/dev-macos-arm64/Hello Spark-dev.app"
cmp "$wasm" "$app/Contents/Resources/main.wasm"
for file in bun main main.js; do
  test ! -e "$app/Contents/MacOS/$file"
  test ! -e "$app/Contents/Resources/$file"
done
echo "$app"
