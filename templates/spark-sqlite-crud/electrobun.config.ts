import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "SQLite Todos",
		identifier: "dev.electrobun.spark.sqlite-crud",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true },
		views: { mainview: { entrypoint: "src/mainview/index.ts" } },
		copy: {
			"src/mainview/index.html": "views/mainview/index.html",
			"src/mainview/index.css": "views/mainview/index.css",
		},
	},
} satisfies ElectrobunConfig;
