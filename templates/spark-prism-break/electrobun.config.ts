import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Prism Break",
		identifier: "dev.electrobun.spark.prism-break",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
