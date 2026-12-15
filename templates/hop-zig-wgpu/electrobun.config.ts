import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Mandelbrot",
		identifier: "dev.electrobun.hop.zig-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
