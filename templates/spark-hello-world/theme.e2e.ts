import type { DesktopTest } from "electrobun";

export default {
	title: "Hello Spark",
	readyText: "Hello, world!",
	actions: [
		{ click: "Dark mode", expectText: "Light mode" },
		{ click: "Light mode", expectText: "Dark mode" },
	],
} satisfies DesktopTest;
