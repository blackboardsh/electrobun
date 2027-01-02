import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Alchemy",
		identifier: "dev.electrobun.spark.odin-alchemy-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
