import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Alchemy",
		identifier: "dev.electrobun.hop.odin-alchemy-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
