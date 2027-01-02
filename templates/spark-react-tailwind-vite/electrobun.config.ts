import type { ElectrobunConfig } from "electrobun";

// Only the local Vite server sets this in the child process.
const hmr = process.env.HOP_VITE_HMR === "1";

export default {
	app: {
		name: "React + Tailwind",
		identifier: "dev.electrobun.spark.react-tailwind-vite",
		version: "0.0.1",
	},
	build: {
		mainProcess: "spark",
		spark: { entrypoint: "main.ts", treeshake: true, managedUpdateControls: true, view: hmr ? "hmr.html" : "view.html" },
		copy: hmr ? {} : { dist: "views/mainview" },
		watchIgnore: ["dist/**"],
	},
} satisfies ElectrobunConfig;
