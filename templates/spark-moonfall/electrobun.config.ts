import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Moonfall",
		identifier: "dev.electrobun.spark.moonfall",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
