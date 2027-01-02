import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Window Studio",
		identifier: "dev.electrobun.spark.multi-window",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
		copy: { "pages": "views/mainview" },
	},
} satisfies ElectrobunConfig;
