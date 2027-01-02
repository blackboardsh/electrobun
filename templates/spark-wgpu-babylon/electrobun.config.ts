import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Sky Hop",
		identifier: "dev.electrobun.spark.wgpu-babylon",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
