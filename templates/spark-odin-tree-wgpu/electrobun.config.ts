import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Tree Studio",
		identifier: "dev.electrobun.spark.odin-tree-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
