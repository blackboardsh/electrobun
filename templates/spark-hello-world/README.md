# Hello Spark

Try a live counter, spin a 3D cube and browse a random Wikipedia article in one window.

Run `hutch run dev` to launch with live reload. Run `hutch run build` to package the app.

Click **Sparks** to count and **Reset** to start over. Change the theme in the app or from the tray. Hold the cube to stop it, drag to spin it or focus it and use the arrow keys. The webview opens a random Wikipedia article and needs an internet connection.

## Try a first edit

- In `main.ts`, change `count += 1` to `count += 2`. The button in `view.html` reads the new count from a signal.
- In `cube.ts`, change one of the six entries in `material.faceColors` or resize the box in `new THREE.BoxGeometry(1, 1, 1)`.
- In `style.css`, adjust the widths of the stage and webview. Make the window tall and narrow to see them stack.
