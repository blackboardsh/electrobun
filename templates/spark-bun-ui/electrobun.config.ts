import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Task Tracker",
		identifier: "dev.electrobun.spark.bun-ui",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
