import type { DesktopTest } from "electrobun";

export default {
	title: "Vanilla + Tailwind",
	readyText: "Interactive Counter",
	actions: [
		{ click: "Count", expectText: "Count: 1" },
		{ click: "Reset", expectText: "Count: 0" },
	],
} satisfies DesktopTest;
