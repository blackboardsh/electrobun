# Spark QA · Spark

Exercise reactive UI, tray actions, Thumper rendering and a system webview. Run `hutch run qa` to open the Template QA dashboard filtered to Spark apps. The dev script installs the matching release channel of `all` under `.qa` on first use. It keeps process launch and termination outside the guest. Set `HOP_QA_RUNNER` to use a prepared local Template QA project instead.

Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.
