# Spark on iOS Simulator

This experimental target builds one offline Spark window. UIKit supplies a scene and safe area. A WKWebView runs the packaged WebAssembly main process and GPU UI. Native desktop integrations, signing, App Store packaging and physical devices are outside this probe.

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

To interact manually, boot an iPhone simulator in Xcode. In the same template folder run

```sh
xcrun simctl install booted build/dev-ios/dev.electrobun.spark.mobile.app
xcrun simctl launch booted dev.electrobun.spark.mobile
```

Tap Sparks twice, then Reset. The count should change from zero to two and back to zero.
