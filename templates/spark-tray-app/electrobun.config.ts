import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Tray App",
		identifier: "dev.electrobun.spark.tray-app",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
