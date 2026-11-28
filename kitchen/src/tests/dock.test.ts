import { Dock } from "electrobun/main";
import { defineTest, expect } from "../test-framework/types";

export const dockTests = [
  defineTest({
    name: "Dock menu, badge, and progress lifecycle",
    category: "Dock",
    description: "Exercise native Dock customization and clearing through the main-process SDK",
    timeout: 10000,
    async run({ log }) {
      const supported = process.platform === "darwin";
      expect(Dock.isSupported()).toBe(supported);
      try {
        expect(Dock.setMenu([
          { label: "Kitchen", submenu: [{ label: "Sample", action: "sample", data: { value: 1 } }] },
          { type: "separator" },
          { label: "Disabled", action: "disabled", enabled: false },
        ])).toBe(supported);
        expect(Dock.setBadge("2")).toBe(supported);
        for (const value of [0, 0.5, 1]) expect(Dock.setProgress(value)).toBe(supported);
        expect(Dock.setMenu([{ label: "Replaced", action: "replaced" }])).toBe(supported);
        log(supported ? "Native Dock customizations applied and replaced" : "Unsupported setters returned false");
      } finally {
        expect(Dock.setMenu(null)).toBe(supported);
        expect(Dock.setBadge("")).toBe(supported);
        expect(Dock.setProgress(null)).toBe(supported);
      }
    },
  }),
];
