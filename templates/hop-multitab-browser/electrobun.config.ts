import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Tab Browser",
		identifier: "dev.electrobun.hop.multitab-browser",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
