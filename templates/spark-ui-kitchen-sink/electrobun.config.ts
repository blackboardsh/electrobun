import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Component Studio",
		identifier: "dev.electrobun.spark.studio",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
