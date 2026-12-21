# Experimental iOS builds

This experimental target builds one offline Spark window. UIKit supplies a scene and safe area. A WKWebView runs the packaged WebAssembly main process and GPU UI. For a local HTML interface, use the spark-mobile-webview, mobile-zig or mobile-rust template. Mobile builds leave updates to the store and omit the Electrobun desktop updater.

Use a macOS host with full Xcode selected, an installed iOS simulator runtime and Node 24. Build the mobile branch of Hutch and put its engine on your path. Install the browser compiler dependencies and provide the Spark browser kit under `package/dist/api/hop` (the probe uses the Electrobun 2.0.9-beta.36 browser kit).

From the Electrobun checkout run

```sh
npm ci --prefix package/src/browser/hop
export ELECTROBUN_MOBILE_SDK="$PWD/package/src/mobile"
export SPARK_BROWSER_OUT="$PWD/package/dist/api/hop"
cd templates/spark-mobile
hutch-engine electrobun build --target=ios
node ../../package/src/mobile/ios/smoke.mjs build/dev-ios/dev.electrobun.spark.mobile.app
```

The smoke test creates a temporary simulator, installs the app, checks that Spark reports readiness, saves `spark-ios.png` in the current working directory and deletes that simulator. Cold startup can take several minutes.

Use `hutch-engine electrobun build --target=ios --run` to build and launch. To install manually, boot an iPhone simulator in Xcode. In the same template folder run

```sh
xcrun simctl install booted build/dev-ios/dev.electrobun.spark.mobile.app
xcrun simctl launch booted dev.electrobun.spark.mobile
```

Tap Sparks twice, then Reset. The count should change from zero to two and back to zero.

## Build for iPhone

Give the app a unique bundle identifier in `electrobun.config.ts`. Select full Xcode on the Mac. For Zig, install Zig or set `ZIG` to its absolute path. For Rust, install `aarch64-apple-ios` for a physical device and `aarch64-apple-ios-sim` for an Apple silicon simulator with rustup.

```sh
hutch-engine electrobun build --target=ios --device
```

Without `APPLE_TEAM_ID` this checks the arm64 build against the iPhoneOS SDK. To install it on a phone, sign in to Xcode with the team that owns the bundle ID, register or pair the device, export the team's ten-character `APPLE_TEAM_ID` and rebuild. Xcode can create or update provisioning profiles when a team is set. Use Xcode's Devices and Simulators window to install `build/device-ios/<identifier>.app`.

## Archive and export

Set `build.mobile.icon` to a project-relative path to an opaque 1024 × 1024 PNG. Set `build.mobile.buildNumber` to a positive integer or export `BUILD_NUMBER` to override it. Increment this for each upload. The numeric part of `app.version` becomes the marketing version. Set `build.mobile.entitlements` and `build.mobile.privacyManifest` to project-relative file paths if your app needs them.

Use an Apple Developer Program team with distribution signing configured in Xcode. For API key authentication, set `APP_STORE_CONNECT_API_KEY_PATH` to the private key file, `APP_STORE_CONNECT_KEY_ID` to its key ID and `APP_STORE_CONNECT_ISSUER_ID` to its issuer ID. Keep credentials outside the project. You still need `APPLE_TEAM_ID` and signing access.

```sh
hutch-engine electrobun build --target=ios --env=stable
```

This generates an iPhone archive under `build/stable-ios/<identifier>.xcarchive` and an IPA under `build/stable-ios/export/`. Keep the archive for its debug symbols. The command stops after export.

## Send a build to App Store Connect

Create an App Store Connect record with the matching bundle ID and review signing, privacy declarations and store requirements before uploading. The following command rebuilds, exports and **uploads** the archive to Apple.

```sh
hutch-engine electrobun build --target=ios --env=stable --upload-testflight
```

After processing, manage test groups, compliance and review in App Store Connect. Hutch does not submit a public release.
