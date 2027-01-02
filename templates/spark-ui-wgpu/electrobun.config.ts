import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Fractal Studio",
		identifier: "dev.electrobun.spark.ui-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
