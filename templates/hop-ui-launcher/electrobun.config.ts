import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Quick Launch",
		identifier: "dev.electrobun.hop.ui-launcher",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
