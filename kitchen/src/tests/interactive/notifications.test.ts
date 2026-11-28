import { Utils } from "electrobun/main";
import { defineTest, expect } from "../../test-framework/types";

export const notificationTests = [
  defineTest({
    name: "macOS notification click metadata",
    category: "Notifications (Interactive)",
    description: "Verify an actual delivered notification click reaches the main process with its identifier and metadata",
    requires: { platform: "darwin" },
    interactive: true,
    timeout: 130000,
    instructions: [
      "Run Kitchen as a packaged app with notifications enabled in System Settings",
      "Allow notifications if macOS requests permission",
      "Keep Kitchen active and click the 'Electrobun notification regression' banner or its entry in Notification Center",
      "The test passes only after the real click returns the expected metadata; dismissing it does not pass",
    ],
    async run({ log }) {
      const id = `kitchen-notification-${Date.now()}`;
      const data = { report: "quarterly", text: 'Quotes " and newline\n', sequence: 384 };
      let unsubscribe = () => {};
      let timeout: ReturnType<typeof setTimeout> | undefined;
      try {
        await new Promise<void>((resolve, reject) => {
          unsubscribe = Utils.onNotificationClick((event) => {
            if (event.id !== id) return;
            try {
              expect(event.data).toEqual(data);
              expect(event.actionIdentifier).toBe("default");
              log(`Received real notification click for ${event.id}`);
              resolve();
            } catch (error) {
              reject(error);
            }
          });
          timeout = setTimeout(() => reject(new Error("No matching notification click received within two minutes")), 120000);
          const returnedId = Utils.showNotification({
            id,
            title: "Electrobun notification regression",
            subtitle: "Click to finish the Kitchen test",
            body: "This checks foreground presentation and metadata delivery.",
            data,
            showWhenFocused: true,
            silent: true,
          });
          expect(returnedId).toBe(id);
          log(`Waiting for notification click: ${id}`);
        });
      } finally {
        unsubscribe();
        if (timeout !== undefined) clearTimeout(timeout);
      }
    },
  }),
];
