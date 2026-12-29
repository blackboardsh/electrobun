# GPU UI on iPhone

This source host runs an app's linked Spark component and the native Zig UI engine in one process. UIKit provides the safe area, keyboard and display link. A CAMetalLayer presents Thunder draws, with the retained CPU renderer available for unsupported frames. No JavaScript, WebKit, desktop native wrapper or dynamic guest library is required.

The entry point is `EBGPUViewController`. Add it to the app's window and put the resources used by the app in `spark/` in its bundle. Call `wake` when an asynchronous model change needs a frame. Rendering otherwise follows input, size changes, animation and caret deadlines. One controller owns one layer and one application. A value of 1 in `rendererBackend` means Metal drew the last frame, 2 means CPU, and 0 means no successful frame yet.

## Link an application

Use the [static component compiler](../../hop/native/aot/README.md) with a trusted Wasm input built by the app developer. Compile `engine.zig` for the matching device or simulator triple. Give the root module the following dependencies.

* `electrobun_ui` is the Zig module rooted at `../../ui-core/src/root.zig`.
* `component_device` is `../../hop/native/component_device.zig` with that same UI module as a dependency.
* `mobile_app` supplies the app's bindings and an `App` struct. The struct has a default initializer and implements `init(*Ui, resourceDirectory) !void`, `resize(width, height) !void`, `reconcile() !void`, `afterLayout() !bool` and `deinit() void`. The host keeps the struct at a stable address until shutdown. Return true from afterLayout when a geometry change requires a new guest frame.
* To call the linked guest in the app module, use `Vm.initStatic` from `../../hop/native/aot/component_vm.zig`. Keep the VM and retained patch tree in application state. Only services explicitly implemented by that app are available.

Link both archives with `EBGPUViewController.mm`, `metal.mm` and the app's own entry point. Compile as Objective-C++20 with ARC. Add the directory containing `ui.inc` to the header search path. Generate the file from the matching UI engine's `render/ui.wgsl` with `../../hop/native/shader.py`. Link UIKit, Foundation, CoreFoundation, CoreText, CoreGraphics, QuartzCore, Metal and ImageIO. The pre-existing HTML mobile template still uses the separate WebKit host.

## Keyboard hints

Set keyboard hints on the focused GPU UI control. For example, an email address can serve as the user name while the keyboard offers an @ key.

```html
<input type="email" autocomplete="username" enterkeyhint="next">
<input type="password" autocomplete="current-password" enterkeyhint="go">
<textarea enterkeyhint="send" autocapitalize="sentences" autocorrect="on" spellcheck="true"></textarea>
```

- `inputmode` takes precedence over `type`. Choose `text`, `numeric`, `decimal`, `tel`, `email`, `url` or `search`. Use `none` to request hardware input without the software keyboard. Provide a visible submit button for keypads that lack Return.
- `enterkeyhint` requests a label such as `next`, `go`, `done`, `send` or `search`. Handle the resulting Enter key or form submission in the app to advance focus or send a message.
- `autocomplete` supplies content hints such as `username`, `email`, `one-time-code`, `current-password` and `new-password`. Use `type="password"` for secure entry. Test [Password AutoFill](https://developer.apple.com/documentation/security/enabling-password-autofill-on-a-text-input-view) separately on a device.
- Capitalization, autocorrection and spelling checks default to off. Opt in for prose. Secure fields, code editors and terminals keep these features off.

## Text composition

UIKit keyboards can build a candidate over multiple keystrokes, for example while converting Japanese kana to kanji. GPU UI renders the tentative text in ordinary fields. Handle the committed input event for edits. While composing, UIKit handles candidate navigation and Escape cancels the draft. A change of focus or suspension discards an unfinished candidate.

The `UITextInput` document exposes only the current candidate. It never mirrors committed field contents, passwords or terminal scrollback. Password and `data-private` controls take committed text directly. Native text selection handles and corrections that require reading surrounding content are unavailable.

For a terminal, use `<textarea readonly data-gpu-terminal="true"></textarea>` and handle `App.key(name, value, flags)`. The host keeps tentative text out of the viewport and the PTY. A commit arrives once with an empty key name and a UTF-8 value. The app remains responsible for safe paste handling and forwarding committed text to the PTY.

## Pull to refresh

Attach `.pullToRefresh("reload", state.flag("loading"))` to a Spark viewport with `overflow-y:auto`. Start the request on the `reload` action and set `loading` until it completes or fails. For a synchronous action the second argument defaults to false. Include a Refresh button that invokes the same action for VoiceOver, keyboard and pointer users.

Only a direct downward pull starting at the top of the nearest scroll container can trigger the action. A captured drag, a swipe that reaches the top later, momentum, or a cancelled contact never requests a refresh. The progress indicator stays inside the list and does not change its scroll offset.

## Accessibility

Use native HTML control types, label fields and provide an `aria-label` for icon buttons. The UIKit surface exposes visible controls and text as accessibility elements on demand. Names, descriptions, toggle states and slider values come from GPU UI's shared semantic tree. VoiceOver can activate a button, focus an input, adjust a range or scroll the list containing an element. The surface retains element identity across layout changes and redraws. Passwords and `data-private` input values stay out of the semantic snapshot. Keep secrets out of labels and descriptions as well.

The host follows Reduce Motion changes while the app is open. GPU UI settles CSS transitions automatically. Put nonessential keyframe animations inside `@media (prefers-reduced-motion: no-preference)`.

### Dynamic Type

Use `env(preferred-text-scale, 1)` to follow the user's text size. UIKit supplies the ratio between the current Body font size and its default size. Changing the preference reflows styles that use it. Existing fixed sizes keep their dimensions.

```css
.message { font-size: calc(17px * env(preferred-text-scale, 1)); line-height: 1.4; }
.message strong { font-size: 1.125em; }
```

Apply the scale once. Let children inherit the result or use `em`. Prefer wrapping labels and flexible heights so large text has room to grow. This scales text independently of the screen's pixel density.

## Validation and limits

The file headers of `controller_test.mm` and `metal_test.mm` give reproducible local commands. One exercises the UIKit controller with a recording engine, the other submits to a Metal layer and checks pixels and fallback. Verify a real linked application on Simulator and hardware before distribution.

On a device, check the largest accessibility text size, candidate placement with an international keyboard, key repeat with a hardware keyboard, and focus order, spoken labels and activation with VoiceOver. The host supplies no network session, account storage or remote terminal service. Use the [push SDK](../notifications/README.md) separately for apps that support notifications.
