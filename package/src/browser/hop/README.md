# Hop browser prototype

Run from the Electrobun checkout with Zig 0.17.0 and Node 24. Set ZIG to the absolute path to Zig if the pinned vendor toolchain is outside the worktree.

```sh
package/src/ui-core/build-browser.sh
cd package/src/browser/hop
npm ci
node test.mjs
node test-gpu.mjs
node build.mjs
```

The GPU test requires a WebGPU adapter. Set HOP_FRAME to write an optional 400 × 300 RGBA readback. The other test checks a real compile, diagnostics, template, pointer and keyboard dispatch, signal update, resize and recompilation.

The build stages a browser-only kit at package/dist/api/hop. Point the local Dash build's HOP_DEVKIT at package/dist. This deliberately avoids shipping a native devkit or touching Hutch.

## Current boundary

The compiler Worker uses the stock AssemblyScript frontend with a virtual resolver for main.ts and the Hop SDK. The guest Worker receives a compiled module. It can import only the window, tray, numeric signal and abort functions. The guest has a 16 MiB memory maximum and a two-second response deadline. Each launch owns a disposable guest and a separate UI engine instance. This is for trusted local edits. The shell still processes templates and CSS on its own thread.

The host mounts view.html and style.css. Use onclick={bump} with a named zero-argument export. The SDK uses AssemblyScript's UTF-16 strings. The guest writes numeric state through signal(name, value). A headless module can omit the Hop SDK entirely. There is no npm resolution, general-purpose filesystem or async task scheduler.

GPU UI uses the same Zig template engine, portable text backend, frame builder and WGSL as desktop. The browser adapter draws single-pass frames, falling back to the CPU renderer for layers and image commands or if WebGPU is unavailable. The starter includes a subset font. The icon belongs to the shell. Input currently covers pointer events and button navigation, not a full text input system.

## Tray actions

Call tray("Show Hello Hop") to register a restore command. Add trayItem("Reset Counter", "reset") or trayCheckbox("Dark Mode", "toggleDark", dark) using the name of a zero-argument export. Call trayCheckbox again with the same handler to reflect changed state. The starter also publishes a numeric dark signal which changes the template class without reloading the app.
