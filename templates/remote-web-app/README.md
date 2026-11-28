# Hosted web app

A local desktop shell containing a persistent, sandboxed remote webview, with
Back, Reload and Home controls. The default page is `https://example.com/`.

## Run and customize

```sh
hutch run install
hutch run dev
```

Set your title, URL and persistent partition in `src/shared/hosted-app.ts`.
Set the app name, identifier and version in `electrobun.config.ts`.
Navigation is restricted to the home URL's origin. Add exact origins required
by your site, such as a sign-in provider, to `additionalOrigins`; redirects to
other origins are blocked. These rules restrict top-level navigation, not the
site's subresource requests.

The local shell keeps the native titlebar on Windows/Linux and uses inset
traffic lights with a drag region on macOS. The child has no Electrobun RPC
access. The `sandbox` attribute disables Electrobun RPC; it is not a promise of
an OS process sandbox. Login data lives in the named persistent partition.

New-window requests are reported in the status bar. Add popup or external-link
handling suitable for your product before depending on a sign-in flow that
opens another window. Test redirects, cookies, downloads and sign-in on each
target renderer. This template does not guarantee compatibility with every
authentication provider. Network errors are shown by the embedded browser;
Reload retries the current page and Home returns to your configured URL.

To use bundled Chromium instead of the native webview, enable `bundleCEF` for
your target OS in `electrobun.config.ts` and set `renderer="cef"` on the child
element before it is attached in `src/mainview/index.ts`.

## Package

```sh
hutch run build
```

Build on the target operating system. macOS creates a DMG by default; configure
code signing and notarization for distribution. Windows and Linux use their
normal installer outputs. For custom artifact processing, add a `postPackage`
hook under `scripts` in `electrobun.config.ts`; use `postBuild` or `postWrap`
for changes that must happen before signing.

See the [hosted-app guide](https://framework.blackboard.sh/electrobun/guides/remote-web-apps/)
and [build configuration](https://framework.blackboard.sh/electrobun/apis/cli/build-configuration/).
