# Spark Mobile

Build a single-window Spark app from one AssemblyScript entrypoint, GPU UI template and stylesheet.
Tap the counter to increment it or tap Reset to restore zero.

The iOS app uses a UIKit scene and WKWebView. The Android app uses an Activity and
Android WebView. They run the same bundled WebAssembly and Spark browser UI runtime
offline. The HTML file you edit is a GPU UI template. The build creates the host page.
Both targets use the system web engine to run Spark. Neither ships a browser engine
or an AssemblyScript compiler.

## Build tools

Use the experimental Hutch engine with the mobile target selector. From a checkout
of [Hutch](https://github.com/blackboardsh/hutch/tree/prototype/mobile-combined) at
`20750d92db35a2c90e4a265098813d6e38a66d75`, run

```sh
bash scripts/setup.sh
./vendors/zig/zig build
export HUTCH_ENGINE="$PWD/zig-out/bin/hutch-engine"
```

From the Electrobun repository root, use Node 24 and the
[local Spark browser kit](../../package/src/browser/hop/README.md).
Alternatively, prepare the tested browser runtime from a published beta on macOS or Linux.

```sh
npm ci --prefix package/src/browser/hop
kit=$(mktemp -d)
curl -fsSL https://github.com/blackboardsh/electrobun/releases/download/v2.0.9-beta.36/electrobun-spark-browser.tar.gz -o "$kit/browser.tar.gz"
echo "fc0f0c4882a40cfbb1d3a7291ef19c8081f86781175805c8b878c27dffffec54  $kit/browser.tar.gz" | shasum -a 256 -c - && tar -xzf "$kit/browser.tar.gz" -C "$kit"
export SPARK_BROWSER_OUT="$kit/api/hop"
```

Stage the SDK once. You can move the resulting directory anywhere and point
`ELECTROBUN_MOBILE_SDK` at it. The directory must be new.

```sh
node --test package/src/mobile/stage.test.mjs
node package/src/mobile/stage.mjs
export ELECTROBUN_MOBILE_SDK="$PWD/package/dist/mobile"
cd templates/spark-mobile
```

## iOS Simulator

Install full Xcode and an iPhone simulator runtime on macOS. The smoke test creates
a temporary simulator, checks Spark startup, captures a screenshot and deletes the simulator.

```sh
"$HUTCH_ENGINE" electrobun build --target=ios
node ../../package/src/mobile/ios/smoke.mjs build/dev-ios/dev.electrobun.spark.mobile.app
```

To keep using the app in an already booted simulator, run

```sh
xcrun simctl install booted build/dev-ios/dev.electrobun.spark.mobile.app
xcrun simctl launch booted dev.electrobun.spark.mobile
```

## Android

Install JDK 17 or 21, zip, Android SDK platform 35, platform tools and build tools 35+
on Linux or macOS. Set `ANDROID_HOME` and put the JDK and adb on PATH.
The packager creates a debug key under ~/.android if needed. With an emulator running, use

```sh
"$HUTCH_ENGINE" electrobun build --target=android
adb -e install -r build/dev-android/dev.electrobun.spark.mobile.apk
adb -e shell am start -W -n dev.electrobun.spark.mobile/dev.electrobun.mobile.MainActivity
```

See the [Android smoke test](../../package/src/mobile/android/README.md) for the tap check.

## Current limits

This development prototype expects a single responsive surface, local TypeScript
modules, view.html and style.css. Counter state lasts for the lifetime of the surface.
Desktop tray APIs and multiple windows are unavailable. No network access is required by the demo.

Use [Pocket Notes](../spark-mobile-notes) to try persistent storage and sharing.
For device builds and store packaging see the [iOS](../../package/src/mobile/ios/README.md)
and [Android](../../package/src/mobile/android/README.md) guides. The counter
requires an app icon and a unique application identifier before distribution.
