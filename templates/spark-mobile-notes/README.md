# Pocket Notes

A mobile Spark app with GPU UI. Type a short note and tap Add. Tap a saved note to edit, share or delete it. You can undo the last deletion before another save. The notes and light or dark appearance persist in the app's private storage.

Follow the [mobile build setup](../spark-mobile/README.md) and run these commands from this folder for the platforms you have installed.

```sh
"$HUTCH_ENGINE" electrobun build --target=ios
"$HUTCH_ENGINE" electrobun build --target=android
```

The bundle identifier is `dev.electrobun.spark.notes`. Change it before signing your own build. The included icon is a 1024 × 1024 RGB PNG.
