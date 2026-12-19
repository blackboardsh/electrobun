# Spark Lab

This mobile kitchen sink exercises Spark GPU UI, the system keyboard, private file storage, native sharing, HTTPS and lifecycle callbacks. Follow the [mobile build setup](../spark-mobile/README.md) and build from this folder with the identifier `dev.electrobun.spark.kitchensink`.

1. Save a message and relaunch. Confirm the message survives. Edit it, tap Load to revert, then tap Share message to open the system sheet.
2. Tap Delete. Relaunch and check that the example message returns.
3. Tap Fetch Electrobun package to request public metadata from the npm registry. The network test needs an internet connection and a server that allows cross-origin requests.
4. Leave the app and return. The Lifecycle card shows the resume count for this process.
