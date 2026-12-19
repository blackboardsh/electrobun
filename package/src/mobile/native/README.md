# Native mobile main processes

The Zig and Rust mobile examples run application logic in an in-process native
library. A bundled, self-contained page supplies the UI through WKWebView on
iOS or the Android system WebView. These targets use the small C interface in
[mobile.h](mobile.h). Desktop window, updater and tray APIs are unavailable.

Start with [mobile-zig](../../../../templates/mobile-zig) or
[mobile-rust](../../../../templates/mobile-rust). Use the mobile build of Hutch,
the [mobile SDK setup](../../../../templates/spark-mobile/README.md) and the
appropriate platform SDK. For Zig, use 0.17 on PATH or set `ZIG` to its full
executable path. For Rust, use rustup with Rust 2024 edition support, or set
`RUSTC` to a toolchain with the cross targets installed.

```sh
# Apple Silicon iOS simulator and physical device
rustup target add aarch64-apple-ios-sim aarch64-apple-ios
# Intel Mac iOS simulator
rustup target add x86_64-apple-ios
# Android emulator and device libraries
rustup target add x86_64-linux-android aarch64-linux-android
```

For Android install a recent side-by-side NDK under ANDROID_HOME/ndk, or
set ANDROID_NDK_HOME explicitly. The native build hosts are Linux x64 and
macOS. From one of the example folders, run the command for your target.

```sh
"$HUTCH_ENGINE" electrobun build --target=ios
"$HUTCH_ENGINE" electrobun build --target=android
```

Set `build.mainProcess` to `"zig"` or `"rust"`. Under `build.mobile`,
`entrypoint` selects a single library source root and `webview` selects
the local HTML document. Relative source imports work. This prototype calls
the compiler directly and does not run Cargo or Zig package build scripts.

## Messages

The host calls `electrobun_mobile_dispatch` with UTF-8 messages. It sends
`start`, `pause` and `resume` for page startup and lifecycle transitions.
Treat them as repeatable. A new page or scene can reuse the same library.
JavaScript can call the same function asynchronously.

```js
const value = await window.electrobunMobile.dispatch("bump")
document.querySelector("output").value = value
```

A message is a UTF-8 string of up to 64 KiB without NUL characters. The
returned string is borrowed from the application and copied by the host.
Avoid long-running work in handlers because iOS runs them on the UI thread.
Keep the bridge restricted to trusted local UI. The examples exercise native
execution through a counter, a language identifier and a Unicode round trip.

From the repository root run `node --test package/src/mobile/native/test.mjs`.
It exercises the C contract on macOS, verifies iOS archive architecture and
checks JNI linkage when the Android SDK and NDK are configured.
