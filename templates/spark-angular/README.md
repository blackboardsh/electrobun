# Angular · Spark

Try an Angular counter in a desktop webview and edit its standalone component with live reload.

Spark runs the main process. The system webview loads the local Vite bundle. Use `hutch run dev:hmr` for live edits in `src/mainview`.

Run `hutch run install` once to install dependencies. Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.
