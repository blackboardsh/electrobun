import { spawn } from "node:child_process";
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import { resolve } from "node:path";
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
	}, react(), tailwindcss()],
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
