import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Color Picker",
		identifier: "dev.electrobun.spark.ui-color-picker",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
		copy: { "picker.html": "views/mainview/index.html" },
	},
} satisfies ElectrobunConfig;
