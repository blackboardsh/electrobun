import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hosted App",
		identifier: "dev.electrobun.spark.remote-web-app",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
