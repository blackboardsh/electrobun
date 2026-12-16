import { spawn } from "node:child_process";
import { defineConfig } from "vite";
import angular from "@analogjs/vite-plugin-angular";
import { resolve } from "path";
import { electrobunViteAliases } from "./.hutch/devkit/api/config/electrobun-vite";

export default defineConfig({
	plugins: [{
		name: "hop-dev-window",
		apply: "serve",
		configureServer(server) {
			server.httpServer?.once("listening", () => {
				const app = spawn("hutch", ["electrobun", "dev"], {
					stdio: "inherit",
					env: { ...process.env, HOP_VITE_HMR: "1" },
				});
				server.httpServer?.once("close", () => app.kill());
				app.once("exit", (code) => {
					process.exitCode = code ?? 1;
					void server.close();
				});
			});
		},
	}, angular({ tsconfig: resolve(__dirname, "src/mainview/tsconfig.app.json") })],
	resolve: {
		alias: electrobunViteAliases(resolve(__dirname, ".hutch/devkit")),
	},
	root: "src/mainview",
	base: "./",
	build: {
		outDir: "../../dist",
		emptyOutDir: true,
	},
	server: {
		host: "127.0.0.1",
		port: 5173,
		strictPort: true,
	},
});
