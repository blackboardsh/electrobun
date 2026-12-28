# Tab Browser · Spark

Browse in tabs with independent histories and an animated sunset on each new tab.

Run `hutch run dev` to browse with your system webview. Use `hutch run build` to package the app.

A new tab opens on a local sunset. Press **Pause animation** for a still view. Enter an HTTPS address and press Enter, or choose **Random Wikipedia article**. Use **+** to open another tab. Each tab keeps its own page, history and unfinished address.

**Pin this page** saves one address for the session. Choose **Menu** in any tab to open the pin, visit the Electrobun home page or copy a link.

## How it works

- GPU UI draws the tab strip, toolbar and menu. Thunder draws the sky, swaying tree and water from reusable textures in `artwork.ts`. The scene respects reduced motion and stops drawing while a page is active.
- Each tab creates a sandboxed `BrowserView` on its first navigation. Switching tabs hides the previous view. Closing a tab removes its view. Closing the last tab starts a fresh sunset.
- The three visible tab buttons follow the selection. Open up to 16 tabs in one window.
- The active view sits below the 100-pixel toolbar area. On resize, `getContentBounds()` gives the available space in logical pixels. Keep the layout constants in `main.ts` and `style.css` in sync.
- `setMask` cuts a rectangle from the active view. Clicks there reach the GPU UI menu underneath. If clipping is unavailable the page moves to the right until the menu closes.

Native tabs share the default session, including cookies. The app accepts HTTPS addresses and has no script bridge to websites. Spark OS previews a subset of websites in its reader. Choose **Reader** there to read article text, or **Page** to return to the site layout. Test page scripts, keyboard input and clipping in a native build.
