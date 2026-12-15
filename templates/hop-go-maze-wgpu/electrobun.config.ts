import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Maze Solver",
		identifier: "dev.electrobun.hop.go-maze-wgpu",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
	},
} satisfies ElectrobunConfig;
