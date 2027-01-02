import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Cursor Bunny",
		identifier: "dev.electrobun.spark.cursor-bunny",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
