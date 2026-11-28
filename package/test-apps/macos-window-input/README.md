# macOS window input integration fixture

Run from the repository root on a macOS desktop with existing Accessibility and
CGEvent posting permissions for the calling terminal:

```sh
HUTCH_ELECTROBUN_DEVKIT_ROOT="$PWD/package/dist" \
ELECTROBUN_REQUIRE_OS_INPUT=1 \
ELECTROBUN_WINDOW_INPUT_REPORT=/tmp/electrobun-window-input-bun.json \
node package/scripts/test-macos-window-input-os.mjs --runtime=bun
```

Use `--runtime=cottontail` to check the other runtime. The runner builds a packaged
app using the local devkit, moves the actual desktop pointer, and needs exclusive
use of the desktop during its run. It restores the pointer and closes its app.
The SDK version is read from the local devkit manifest for every build.
Without existing permissions it skips unless `ELECTROBUN_REQUIRE_OS_INPUT=1` is
set; it does not prompt for permissions or change system preferences.

The checks cover two CSS drag-region gestures, intermediate window frame progress,
release stopping movement, one click delivered to an inactive window, and a
double-click following the current macOS titlebar preference. Reports include
frame deltas and native wrapper, core, preload, and fixture source SHA-256 hashes.
These single-display checks do not exercise Spaces or a physical display change.

The regular native input fixture remains
`node package/scripts/test-macos-window-input.mjs`; it covers stale gesture
rejection and all titlebar preference branches without injecting desktop input.
