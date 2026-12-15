import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Bunny",
		identifier: "dev.electrobun.hop.bunny",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
