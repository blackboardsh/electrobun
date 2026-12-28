import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Component Studio",
		identifier: "dev.electrobun.spark.studio",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", managedUpdateControls: true },
		mac: { bundleThunder: false },
		win: { bundleThunder: false },
		linux: { bundleThunder: false },
	},
} satisfies ElectrobunConfig;
