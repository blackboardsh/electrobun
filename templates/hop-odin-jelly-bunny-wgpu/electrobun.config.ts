import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Jelly Bunny",
		identifier: "dev.electrobun.hop.odin-jelly-bunny-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
