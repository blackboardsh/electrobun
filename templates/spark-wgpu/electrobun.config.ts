import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Triangle",
		identifier: "dev.electrobun.spark.wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
