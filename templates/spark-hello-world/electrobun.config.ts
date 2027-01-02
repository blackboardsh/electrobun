import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hello Spark",
		identifier: "dev.electrobun.spark.hello-world",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
