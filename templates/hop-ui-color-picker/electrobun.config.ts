import type { ElectrobunConfig } from "electrobun";

export default {
	app: {
		name: "Color Picker",
		identifier: "dev.electrobun.hop.ui-color-picker",
		version: "0.0.1",
	},
	build: {
		mainProcess: "hop",
		hop: { entrypoint: "main.ts" },
		copy: { "picker.html": "views/mainview/index.html" },
	},
} satisfies ElectrobunConfig;
