# Hosted App · Spark

Open a hosted HTTPS app in a sandboxed system webview. Set the URL in `view.html`. The original template also exposes per-site navigation rules and partitions, which Spark does not yet expose.

Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.
