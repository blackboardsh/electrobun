import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Task Tracker",
		identifier: "dev.electrobun.hop.bun-ui",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
