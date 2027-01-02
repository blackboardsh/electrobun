import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Light Garden",
		identifier: "dev.electrobun.spark.light-garden",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
