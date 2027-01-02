import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Rally Club",
		identifier: "dev.electrobun.spark.rally-club",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
