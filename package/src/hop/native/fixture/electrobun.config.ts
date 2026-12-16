import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hello Spark",
		identifier: "dev.electrobun.hello-spark",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "src/hop/main.wasm" },
		mac: { bundleCEF: false, bundleWGPU: false, icons: "Hop.iconset" },
	},
} satisfies ElectrobunConfig;
