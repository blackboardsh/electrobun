import { Dock, Utils } from "electrobun/main";
import { defineTest, expect } from "../../test-framework/types";

export const dockInteractiveTests = [
  defineTest({
    name: "Dock submenu selection and tile appearance",
    category: "Dock (Interactive)",
    description: "Verify custom Dock submenus, action data, badge, and progress appearance",
    instructions: [
      "On macOS, the Kitchen Dock icon will show badge 3 and a half-filled progress bar",
      "Right-click the Kitchen Dock icon and open the Kitchen actions submenu",
      "Select Finish Dock test; the badge and progress will clear and the test will finish",
    ],
    interactive: true,
    timeout: 120000,
    async run({ log }) {
      if (!Dock.isSupported()) {
        log("Skipping macOS-only Dock interaction");
        return;
      }
      const wasVisible = Utils.isDockIconVisible();
      let removeListener = () => {};
      let timeout: ReturnType<typeof setTimeout> | undefined;
      try {
        Utils.setDockIconVisible(true);
        expect(Dock.setBadge("3")).toBe(true);
        expect(Dock.setProgress(0.5)).toBe(true);
        log("Dock badge and progress setters accepted; verify the visible tile before selecting the command");
        await new Promise<void>((resolve, reject) => {
          timeout = setTimeout(() => reject(new Error("Dock command was not selected")), 110000);
          removeListener = Dock.on("dock-menu-clicked", (event) => {
            if (event.data.action !== "finish-dock-test") return;
            if ((event.data.data as { token?: string } | undefined)?.token !== "dock-test") {
              reject(new Error("Dock menu selection lost its payload"));
              return;
            }
            log("Dock submenu command delivered its action and payload");
            resolve();
          });
          if (!Dock.setMenu([{
            label: "Kitchen actions",
            submenu: [{ label: "Finish Dock test", action: "finish-dock-test", data: { token: "dock-test" } }],
          }])) reject(new Error("Could not install the Dock test menu"));
        });
      } finally {
        if (timeout !== undefined) clearTimeout(timeout);
        removeListener();
        Dock.setMenu(null);
        Dock.setBadge("");
        Dock.setProgress(null);
        Utils.setDockIconVisible(wasVisible);
      }
    },
  }),
];
