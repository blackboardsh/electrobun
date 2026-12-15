import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Neural Classifier",
		identifier: "dev.electrobun.hop.wgpu-mlp",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
