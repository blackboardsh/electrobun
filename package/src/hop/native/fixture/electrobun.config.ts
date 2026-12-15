import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hello Hop",
		identifier: "dev.electrobun.hello-hop",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "src/hop/main.wasm" },
		mac: { bundleCEF: false, bundleWGPU: false, icons: "Hop.iconset" },
	},
} satisfies ElectrobunConfig;
