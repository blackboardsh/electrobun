import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Fractal Studio",
		identifier: "dev.electrobun.hop.ui-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
