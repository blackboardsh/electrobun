# Spark Kitchen

This Kitchen runs a Spark main process, a reactive GPU UI, a Thumper scene and a local child page. It uses the same public imports as a Spark app.

## Run interactively

Use Hutch with a matching Electrobun devkit that includes the current Spark SDK. From this directory, run `hutch run dev`. To exercise a freshly staged devkit without installing a release, follow the automated check below.

- **Workspace** — Select **Read asset**, edit the text and save. Quit and reopen to verify persistence. **Import text** reads a small text file into the draft. **Save** always writes the private copy. Send a GET request to an HTTPS endpoint you control. Spark OS requires the endpoint to allow browser requests.
- **Desktop** — Center and maximize the window, open the local child page, try both dialog responses and pause the animation from the tray. Drag the stack to rotate it. The pause control and tray checkmark should agree.
- **Inspector** — Move or resize the window and refresh the measurements. The preview reports the virtual desktop. Updater information requires a configured native build.

## Exercise a second window

In **Desktop**, choose **Open child**. A separate window should show the bundled About page. Move it away from the primary window and try **Open child** again. The same window should regain focus. Resize it and choose **Zoom child** twice. The page should enlarge and return to its original size while the main scene keeps animating.

In a native build, put a short note in **Workspace**, return to **Desktop**, then choose **Send note to child**. The child displays the text and replies to the main window. The status line should show the reply, including non-ASCII characters. Spark OS renders a static preview of the bundled page and doesn't run the page's script.

Close the child from its title bar. Reopen it and use **Close child** from the main window. Each time the primary window and its scene should remain active.

## Test a staged devkit

From the repository root, run the following in a graphical desktop session with Node 22 or newer.

```sh
node scripts/test-spark-kitchen.mjs package/dist
```

The directory must contain the target runner, native libraries and `hop-compiler.mjs`. The test builds a throwaway copy with a loopback HTTP endpoint. The checked-in app has no test endpoint and stays interactive. Release checks exercise normal graphics selection and forced CPU rendering.

The guest waits for the ready callback and a scene frame. It checks display and window bounds, bundled resources, private text and binary files, path rejection, updater availability, timers, an HTTP round trip and UTF-8 field access. It creates a separate window, verifies its frame, waits for the local page to load, removes the view and confirms the window still exists. It then closes the child and checks that the primary window survived. Only a successful run sends the second request to `/ping/passed`. The guest validates that response before asking the host to quit. A missing frame, failed assertion or broken callback prevents completion.

To check native page messaging as well, run the following on a machine with a system webview.

```sh
node scripts/test-spark-kitchen.mjs package/dist --test-views
```

The guest sends `Kitchen · 東京` to the local page. It waits for the exact reply before removing the view. No remote page or external service is needed.

The automated suite leaves native dialogs, menu interaction, notifications, clipboard writes and color sampling to the interactive checks above.

To exercise native messaging, profile isolation and windows without a primary
GPU UI window in the same run, use the extended checks.

```sh
node scripts/test-spark-kitchen.mjs package/dist --test-views --session-check --window-check --multi-ui-check
```

The session fixture uses dedicated Kitchen profiles and a reserved example
domain. It verifies cookie creation, per-profile isolation, removal and
rejection of invalid operations without contacting a website.

## Check typed RPC

Run `node scripts/test-spark-kitchen.mjs package/dist --rpc-check` from
the repository root. A separate guest opens a bundled page in the native
system webview. Both sides send concurrent requests. The guest quits after
the page confirms its checks and the guest verifies Unicode and boolean
round trips, an unknown method, an invalid reply type and a timeout.

## Check independent GPU UI windows

The multi-UI fixture opens two independent GPU UI windows with identical
templates. It checks separate reactive range values, Unicode edits, close
notifications and stale handles. A replacement window must start with fresh
state while the surviving window keeps its edits.

## Check independent trays

Run `node scripts/test-spark-kitchen.mjs package/dist --tray-check` on a
desktop with tray support. The fixture starts a tray-only app, sets menus
on two independent trays alongside the original tray, changes a bundled
image, hides and restores a tray, and checks stale handles after removal.

## Tab Browser

Run `node scripts/test-spark-kitchen.mjs package/dist --tabs-check` from
the repository root. Kitchen compiles the Spark Tab Browser template with
three local pages and a test entry point. It checks independent navigation
histories and addresses, pinning a page, keeping a draft across a tab
switch, and releasing a closed view. It needs no external site.

For a manual check, run `hutch run dev` in `templates/spark-multitab-browser`.
Follow a link, switch tabs and go back. Only the active tab should navigate.
Open **Menu** and resize the window. The page should meet the bottom of the
toolbar, and the menu should still accept clicks. Choose **Pin this page**,
select another tab, then choose **Open** followed by the pinned host name.

## Web-only chrome

Run `node scripts/test-spark-kitchen.mjs package/dist --web-chrome-check`.
This uses the smaller runner without a primary GPU UI window or GPU UI
assets. A bundled HTML menu opens and closes over each of two live pages.
On macOS a test-only AppKit observer verifies that points inside and outside
the cutout reach the expected WKWebView in all four states.

## Two Thunder windows

Run `node scripts/test-spark-kitchen.mjs package/dist --scenes-check`.
Each window draws its own triangle using the shared frame callback.
After both scenes render at least three frames, the test closes the first
window and waits for three more frames from the second. It repeats with
CPU rendering forced. The Spark OS test also samples the two canvas colors.
