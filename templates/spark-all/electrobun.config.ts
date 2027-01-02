import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Spark QA",
		identifier: "dev.electrobun.spark.all",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
