import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Tray App",
		identifier: "dev.electrobun.hop.tray-app",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
