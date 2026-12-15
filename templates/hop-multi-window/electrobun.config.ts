import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Window Studio",
		identifier: "dev.electrobun.hop.multi-window",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
		copy: { "pages": "views/mainview" },
	},
} satisfies ElectrobunConfig;
