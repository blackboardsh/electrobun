import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hello Hop",
		identifier: "dev.electrobun.hop.hello-world",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
