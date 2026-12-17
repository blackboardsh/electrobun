# Spark Kitchen

This Kitchen runs a Spark main process, a reactive GPU UI, a Thumper scene and a local child page. It uses the same public imports as a Spark app.

## Run interactively

Use Hutch with a matching Electrobun devkit that includes the current Spark SDK. From this directory, run `hutch run dev`. To exercise a freshly staged devkit without installing a release, follow the automated check below.

- **Workspace** — Select **Read asset**, edit the text and save. Quit and reopen to verify persistence. **Import text** reads a small text file into the draft. **Save** always writes the private copy. Send a GET request to an HTTPS endpoint you control. Spark OS requires the endpoint to allow browser requests.
- **Desktop** — Center and maximize the window, open the local child page, try both dialog responses and pause the animation from the tray. Drag the stack to rotate it. The pause control and tray checkmark should agree.
- **Inspector** — Move or resize the window and refresh the measurements. The preview reports the virtual desktop. Updater information requires a configured native build.

## Test a staged devkit

From the repository root, run the following in a graphical desktop session with Node 22 or newer.

```sh
node scripts/test-spark-kitchen.mjs package/dist
```

The directory must contain the target runner, native libraries and `hop-compiler.mjs`. The test builds a throwaway copy with a loopback HTTP endpoint. The checked-in app has no test endpoint and stays interactive. Release checks exercise normal graphics selection and forced CPU rendering.

The guest waits for the ready callback and a scene frame. It checks display and window bounds, bundled resources, private text and binary files, path rejection, updater availability, an HTTP round trip and UTF-8 field access. Only a successful run sends the second request to `/ping/passed`. The guest validates that response before asking the host to quit. A missing frame, failed assertion or broken callback prevents completion.

The automated suite leaves native dialogs, menu interaction, notifications, clipboard writes and color sampling to the interactive checks above.
