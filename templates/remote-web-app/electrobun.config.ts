import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Hosted App",
		identifier: "com.example.hosted-app",
		version: "0.0.1",
	},
	build: {
		mainProcess: "bun",
		bun: { entrypoint: "src/bun/index.ts" },
		views: { mainview: { entrypoint: "src/mainview/index.ts" } },
		copy: {
			"src/mainview/index.html": "views/mainview/index.html",
			"src/mainview/index.css": "views/mainview/index.css",
		},
		mac: { bundleCEF: false },
		win: { bundleCEF: false },
		linux: { bundleCEF: false },
	},
} satisfies ElectrobunConfig;
