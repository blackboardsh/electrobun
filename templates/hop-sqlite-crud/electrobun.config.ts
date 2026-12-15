import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "SQLite Todos",
		identifier: "dev.electrobun.hop.sqlite-crud",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
		views: { mainview: { entrypoint: "src/mainview/index.ts" } },
		copy: {
			"src/mainview/index.html": "views/mainview/index.html",
			"src/mainview/index.css": "views/mainview/index.css",
		},
	},
} satisfies ElectrobunConfig;
