import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Clouds",
		identifier: "dev.electrobun.hop.clouds",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
