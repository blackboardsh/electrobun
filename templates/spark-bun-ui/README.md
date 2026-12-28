# Task Tracker · Spark

Organize tasks by priority, filter the list and pick up where you left off after reopening.

Type a task, choose its priority and press Enter or click **Add task**. Click a task name to edit it. Use **All**, **Active** or **Done** together with the priority filter to narrow the list. Each page holds five tasks.

**Clear completed** removes all finished tasks, including those hidden by a filter. **Undo delete** restores the last removal until you make another task change or close the app. Tasks and the light or dark theme are saved in `tasks.txt` in the app’s private storage. The list carries over when you reopen it.

Run `hutch run dev` to launch and `hutch run build` to package. Edit `main.ts` for AssemblyScript logic, `view.html` for GPU UI bindings and `style.css` for layout and theme colors.
