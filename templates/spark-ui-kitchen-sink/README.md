# Component Studio · Spark

An interactive GPU UI kitchen sink with three themes, live controls, a virtual file tree and an editable code sample.

Run `hutch run dev` to edit or `hutch run build` to package. The same files run in Spark OS. Changes stay in memory. The file tree and editor use sample data. Logs generates 80 of 2,000 simulated events at a time and GPU UI recycles the visible rows as you scroll.

Open **Review pass** to try a modal dialog. Tab stays in the dialog. Press Escape, tap the backdrop or choose **Back to controls** to return to the button that opened it.

In **Logs → More**, use the action sheet to jump to the first or last page. **Clear simulated log** empties the list. **Refresh** restores the sample events.

The beginning of `style.css` is the shared Electrobun component stylesheet. The section marked Studio contains the layout and theme overrides. Edit `view.html` for the controls and `main.ts` for their behavior.
