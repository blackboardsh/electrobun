import type { ElectrobunConfig } from "electrobun";

export default {
	app: { name: "BVH Ray Inspector", identifier: "dev.electrobun.rust.bvh", version: "0.0.1" },
	build: {
		mainProcess: "rust",
		rust: {
			manifest: "Cargo.toml",
			binary: "main",
		},
	},
} satisfies ElectrobunConfig;
