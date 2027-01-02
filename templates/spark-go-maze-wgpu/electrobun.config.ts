import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Maze Solver",
		identifier: "dev.electrobun.spark.go-maze-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
	},
} satisfies ElectrobunConfig;
