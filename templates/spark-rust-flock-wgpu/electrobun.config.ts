import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Flocking",
		identifier: "dev.electrobun.spark.rust-flock-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
