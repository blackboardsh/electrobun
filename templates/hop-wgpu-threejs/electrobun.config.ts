import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Physics Playground",
		identifier: "dev.electrobun.hop.wgpu-threejs",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
