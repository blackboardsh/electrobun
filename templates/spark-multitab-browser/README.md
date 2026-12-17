# Tab Browser · Spark

Run `hutch run dev` to browse with your system webview. Use `hutch run build` to package the app.

Enter an HTTPS address and press Enter or choose **Go**. Select another tab, then return to the first. The page, its navigation history and any unfinished address stay with that tab. **Menu** opens over the page. Pin a page there and use **Open** to visit it in another tab.

## How it works

- GPU UI draws the tab strip, toolbar and page menu. Each tab creates a sandboxed `BrowserView` on its first visit. Switching tabs hides the previous view. Closing one removes its native view.
- The three visible tab buttons follow the selection. Open up to 16 tabs in one window. Closing the last tab starts a fresh page. Pins and drafts last until you quit.
- The active view sits below the 100-pixel toolbar area. On resize, `getContentBounds()` gives the available space in logical pixels. Keep the layout constants in `main.ts` and `style.css` in sync.
- `setMask` cuts a rectangle from the active view. Clicks there reach the GPU UI menu underneath. If clipping is unavailable the page moves to the right until the menu closes.

Tabs share the default session, including cookies. The app only accepts HTTPS pages and has no script bridge to them. Spark OS previews a subset of websites in its reader. Test navigation, page scripts, keyboard input and clipping in a native build.
