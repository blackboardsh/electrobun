import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Todos",
		identifier: "dev.electrobun.hop.zig-ui",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
