# Experimental Android builds

The Android prototype packages one Spark GPU UI surface inside an Android Activity.
The local WebView hosts the same offline WebAssembly app and UI runtime as the iOS
simulator. The manifest requests INTERNET and disables cleartext traffic. The APK contains the compiled app, UI runtime and font.

Use the experimental mobile branches of Hutch and Electrobun. The build host needs
macOS or Linux, JDK 17 or 21, zip, and an Android SDK with platform 35, build tools
35 or newer and adb. Set `ANDROID_HOME` to the SDK root, put the JDK and
platform-tools on PATH, and stage the Spark browser kit as described in
[the browser kit instructions](../../browser/hop/README.md).

From the Electrobun root with your local Hutch engine on PATH, run

```sh
export ELECTROBUN_MOBILE_SDK="$PWD/package/src/mobile"
cd templates/spark-mobile
hutch-engine electrobun build --target=android
adb install -r build/dev-android/dev.electrobun.spark.mobile.apk
adb shell am start -W -n dev.electrobun.spark.mobile/dev.electrobun.mobile.MainActivity
```

The build reuses the Android debug key at `~/.android/debug.keystore` and creates
it if absent. Application IDs must
use at least two dot-separated Java package components. Keep a single window and
use a responsive layout in `view.html` and `style.css`. Use spark-mobile-webview, mobile-zig or mobile-rust for a local HTML interface. Mobile builds leave updates to the store and omit the Electrobun desktop updater.

For the emulator smoke check use a disposable, unlocked portrait emulator and
Python 3 with Pillow. From the template directory, run

```sh
bash ../../package/src/mobile/android/smoke.sh build/dev-android/dev.electrobun.spark.mobile.apk
```

The test installs the app, checks the runtime startup marker, sends a touch event
and compares two screenshots in the current directory.

## Export a signed Android App Bundle

Install Android SDK platform 36 and Build Tools 36 or newer, plus zip, unzip and the JDK tools. For Zig and Rust apps, also install the Android NDK and the matching compiler. Rust needs the `aarch64-linux-android` and `x86_64-linux-android` targets. Set `ANDROID_NDK_HOME` for an NDK outside the SDK directory.

Give your app a unique `app.identifier` and set `build.mobile.icon` to a project-relative PNG file. Set `build.mobile.buildNumber` to a positive integer or export `BUILD_NUMBER` to override it. Increase this version code with each upload.

| Environment variable | Value |
|---|---|
| `BUNDLETOOL_JAR` | Path to the standalone bundletool JAR |
| `ANDROID_KEYSTORE` | Path to your upload keystore |
| `ANDROID_KEY_ALIAS` | Upload key alias |
| `ANDROID_STORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_PASSWORD` | Key password |

Keep keys outside the project and supply passwords through your secret store. The release command uses jarsigner with environment variable references and validates the signed bundle with bundletool.

```sh
hutch-engine electrobun build --target=android --env=stable
```

Upload `build/stable-android/<identifier>.aab` manually in Google Play Console. Test the app on a device and review store requirements before publishing.
