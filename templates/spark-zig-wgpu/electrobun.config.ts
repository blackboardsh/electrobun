import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Mandelbrot",
		identifier: "dev.electrobun.spark.zig-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
