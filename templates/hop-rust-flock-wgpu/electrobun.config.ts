import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Flocking",
		identifier: "dev.electrobun.hop.rust-flock-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
