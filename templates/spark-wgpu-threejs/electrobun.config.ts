import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Physics Playground",
		identifier: "dev.electrobun.spark.wgpu-threejs",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
