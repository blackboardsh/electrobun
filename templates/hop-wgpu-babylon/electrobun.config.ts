import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Sky Hop",
		identifier: "dev.electrobun.hop.wgpu-babylon",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
