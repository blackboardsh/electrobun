# Tea Timer

This template uses the device's system webview for the entire interface. Spark owns the timer state. Follow the [mobile build setup](../spark-mobile/README.md) and build from this folder with the identifier `dev.electrobun.spark.webview`.

Set `build.mobile.webview` to a self-contained HTML file with an explicit `<head>`. Inline your CSS and JavaScript. The packager adds a viewport, the mobile bridge and the compiled Spark worker. The page can make HTTPS requests subject to CORS. Remote scripts, frames and form submissions are disabled.

Register a `spark:signal` listener before startup to read `event.detail.name` and `event.detail.value` from Spark's `signal()` and `text()` calls. After `spark:ready`, call `spark.invoke("selectTea", 300)` to invoke an exported AssemblyScript handler with a number. Inputs with IDs are passed to the worker for `value(id)` on each invocation.

The timer uses elapsed wall time to catch up after the app resumes. It runs only while this page is open and does not schedule background alerts.
