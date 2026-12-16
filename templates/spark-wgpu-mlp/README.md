# Neural Classifier · Spark

Draw a digit on the left, choose its label and save the sample. Test on the right. Like the original, this compares 32 × 32 samples with seven-segment templates using cosine similarity. Spark scores them in Wasm and renders the pads with Thunder. Examples last for this session.

Run `hutch run dev` to launch and `hutch run build` to package.

Edit `main.ts` for the AssemblyScript main process, `view.html` for the GPU UI template and `style.css` for its layout.
