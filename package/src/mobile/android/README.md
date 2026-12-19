# Spark Android development builds

The Android prototype packages one Spark GPU UI surface inside an Android Activity.
The local WebView hosts the same offline WebAssembly app and UI runtime as the iOS
simulator. Android blocks network loads and file access. The manifest requests no
permissions. The APK contains the compiled app, UI runtime and font.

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
it if absent. This prototype supports development builds only. Application IDs must
use at least two dot-separated Java package components. Keep a single window and
use a responsive layout in `view.html` and `style.css`. System trays, native device
APIs, multiple windows, embedded remote sites and Play Store publication are outside
this prototype.

For the emulator smoke check use a disposable, unlocked portrait emulator and
Python 3 with Pillow. From the template directory, run

```sh
bash ../../package/src/mobile/android/smoke.sh build/dev-android/dev.electrobun.spark.mobile.apk
```

The test installs the app, checks the runtime startup marker, sends a touch event
and compares two screenshots in the current directory.
