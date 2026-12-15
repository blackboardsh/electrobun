import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Particles",
		identifier: "dev.electrobun.hop.odin-particles-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
