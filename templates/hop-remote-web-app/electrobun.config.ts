import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hosted App",
		identifier: "dev.electrobun.hop.remote-web-app",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
