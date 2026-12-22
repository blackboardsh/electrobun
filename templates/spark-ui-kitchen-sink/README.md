# Component Studio · Spark

An interactive GPU UI kitchen sink with three themes, live controls, a virtual file tree and an editable code sample.

Run `hutch run dev` to edit or `hutch run build` to package. The same files run in Spark OS. Changes stay in memory. The file tree and editor use sample data. Logs generates 80 of 2,000 simulated events at a time and GPU UI recycles the visible rows as you scroll.

The beginning of `style.css` is the shared Electrobun component stylesheet. The section marked Studio contains the layout and theme overrides. Edit `view.html` for the controls and `main.ts` for their behavior.
