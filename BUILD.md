# Build System

This document describes Electrobun's build system and cross-platform compilation approach.

## Overview

Electrobun uses a custom build system (`build.ts`) that handles:
- Resolving the globally installed Hutch and its selected Cottontail runtime
- Resolving application toolchains and platform artifacts such as Zig, CEF, and WebView2
- Building native wrappers for each platform
- Creating distribution packages

## Platform-Specific Native Wrappers

### macOS
- Single `libNativeWrapper.dylib` with weak linking to CEF framework
- Uses `-weak_framework 'Chromium Embedded Framework'` for optional CEF support
- Gracefully falls back to WebKit when CEF is not bundled

### Windows  
- Single `libNativeWrapper.dll` with runtime CEF detection
- Links both WebView2 and CEF libraries at build time
- Uses runtime checks to determine which webview engine to use

### Linux
**Dual Binary Approach** - Linux builds create two separate native wrapper binaries:

#### `libNativeWrapper.so` (GTK-only)
- Size: ~1.46MB
- Dependencies: WebKitGTK, GTK+3, AppIndicator only
- No CEF dependencies linked
- Used when `bundleCEF: false` in electrobun.config

#### `libNativeWrapper_cef.so` (CEF-enabled)  
- Size: ~3.47MB
- Dependencies: WebKitGTK, GTK+3, AppIndicator + CEF libraries
- Full CEF functionality available
- Used when `bundleCEF: true` in electrobun.config

#### Why Dual Binaries?

Unlike macOS and Windows, Linux doesn't have reliable weak linking for shared libraries. Hard linking CEF libraries causes `dlopen` failures when CEF isn't bundled. The dual binary approach provides:

1. **Small bundle sizes** - Developers can ship lightweight apps without CEF overhead
2. **Flexibility** - Same codebase supports both system WebKitGTK and CEF rendering
3. **Reliability** - No runtime linking failures or undefined symbols

#### Build-Time Binary Selection

The native devkit manifest identifies both wrappers. Hutch selects and stages
the CEF-enabled wrapper only when `build.linux.bundleCEF` is true; otherwise it
uses the GTK-only wrapper. This selection is part of application packaging,
not the thin npm bootstrap.

Both binaries are published with the versioned Electrobun devkit. Hutch resolves
the explicit `electrobun.version` when present, otherwise the npm-paired or
floating channel default, verifies that release's artifacts, and installs them
under `~/.hutch/releases/electrobun`. The thin `electrobun` npm bootstrap
contains no runtime binaries or SDK source.

## Build Commands

All commands are run from the `/package` directory:

```bash
cd electrobun/package
npm ci

# Full build with all platforms
hutch build.ts

# Development build with the kitchen sink test app
hutch dev

# Build Electrobun and run one repository template against package/dist
hutch dev:template hello-world

# Release build
hutch build.ts --release

# CI build
hutch build.ts --ci
```

From `package/`, `hutch dev` builds `package/dist` and launches Kitchen with
that local Electrobun devkit. Running `hutch dev` from `kitchen/` uses its
published version pin instead.

`hutch dev:template <template-name>` applies the same local-devkit workflow to
one source template: it builds `package/dist`, installs the template's configured
dependencies, and launches its `dev` task with the local Electrobun version and
bytes. Release publication leaves the repository source unpinned but adds the
exact release version to the staged template archive.

## Local Cottontail checks

The full Kitchen suite writes to the system clipboard. Use a disposable
desktop session. From `package/`, run `hutch test:vm --cottontail-only` on
macOS, Windows or Linux (x64 or ARM64). The command builds a fresh native
devkit, then builds and runs the complete automated Cottontail Kitchen suite
with the system webview and CEF. Each launch has a 20-minute deadline. Separate
native RPC fixtures exercise both renderers. The runner prints the path to
`summary.json` and the per-stage logs.

Add `--reuse-devkit` only when `package/dist` already contains the build you
want to test. The runner checks the version and native architecture, then
rebuilds both apps. It cannot detect edits made since the devkit was built.
The diagnostic rejects other test selections and the CI setting
`ELECTROBUN_CI_EXCLUDE_COTTONTAIL=1`.

## Hosted VM test experiment

`.github/workflows/test-vm.yml` runs `hutch test:vm` independently of release
publication. The experiment runs on pushes to `ci/test-vm-matrix` that change
the workflow, local actions, package, or Kitchen. It also declares a manual
trigger for use once the workflow is available on the default branch.

Its runner matrix matches the release build: `macos-14`, `ubuntu-24.04`,
`ubuntu-24.04-arm`, `windows-2025`, and `windows-11-arm`. Each job builds the
local devkit and runs all supported Kitchen main processes with system and CEF
webviews, then the unit/native tests, Kitchen tooling, updater lifecycle, and
release checks. Existing platform exclusions still apply, including Odin on
Windows ARM64. Matrix jobs do not fail fast.

Linux runs inside an Xvfb display with an Openbox window manager and a D-Bus
session. macOS and Windows use their hosted desktop sessions. The workflow
installs Hutch through the existing repository action; the package pragma
selects the exact Hutch and Cottontail versions.

Each finished job uploads a `test-vm-<runner>` diagnostic artifact. The
`electrobun-test-vm-*` directory contains `summary.json` and combined/stdout/
stderr logs per stage; nested release-check diagnostics are included too.
Use the first failing stage's log to distinguish a build/setup failure from
an application assertion or timeout. Launches are skipped if the build stage
fails, as in local `test:vm` runs. A successful workflow run is required before
using this experiment as a release gate.

## Hutch and Cottontail

Canonical Hutch and Cottontail releases are published independently of
Electrobun. The Electrobun release workflow downloads and verifies the six
archives from its exact paired upstream Hutch release, then mirrors those same
bytes into the Electrobun GitHub Release under `electrobun-hutch-*` names. Its
`hutch-artifacts.json` binds each mirror's immutable URL, byte size, and SHA-256
digest for the single npm bootstrap; the mirror does not replace the canonical
Hutch release.

The first-line `// @hutch` pragma in `package/hutch.config.ts` pins the exact
Hutch and build-time Cottontail versions used for reproducible Electrobun
builds. The Cottontail bundled into an application is a separate component
pinned by the selected Electrobun devkit manifest.

For full local-stack development, `hutch dev --local` additionally builds and
selects the sibling Hutch launcher, Hutch engine, and Cottontail binary without
changing the published version pins.

## Architecture Support

Electrobun publishes native SDKs and runtime binaries for all six targets:

- **macOS**: ARM64 (Apple Silicon), x64 (Intel)
- **Windows**: ARM64, x64
- **Linux**: ARM64, x64

Windows ARM64 and x64 have separate native builds. Dependency setup selects
build tools for the host architecture and runtime dependencies for the selected
target.

Hutch `0.31.0-canary.2` supports same-OS app builds with `--arch=arm64` or
`--arch=x64` for Zig, Bun, and devkit-pinned Cottontail main processes. Build
tools run on the host while the app packages the target SDK and runtime. `run`
and `dev` use the native architecture; validate cross-built artifacts on their
intended target before publishing them.

See [cross-platform development](docs/src/content/docs/electrobun/guides/cross-platform-development.mdx)
for commands and current cross-build limits.
