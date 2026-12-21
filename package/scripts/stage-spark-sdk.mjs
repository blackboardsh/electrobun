import { createHash } from "node:crypto";
import { lstatSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { fullSDK } from "../src/browser/hop/sdk-files.js";

// Keep the workbench inputs in the existing portable kit. They are already
// distributed for browser apps, including standalone GPU UI entry points.
export const sdkInputs = [
	...fullSDK, "ui.wasm", "ui.wgsl",
	"components/spark.js", "components/terminal.js",
	"components/JetBrainsMono-Regular.ttf", "components/LICENSE-JetBrainsMono.txt",
];

const json = (file) => JSON.parse(readFileSync(file, "utf8"));
const sdkVersion = json(new URL("../package.json", import.meta.url)).version;
const browserPackage = new URL("../src/browser/hop/package.json", import.meta.url);
const { dependencies, devDependencies } = json(browserPackage);
const tools = { assemblyscript: dependencies.assemblyscript, esbuild: devDependencies.esbuild };

export function stageSparkSdk(directory) {
	const require = createRequire(browserPackage);
	for (const [name, pin] of Object.entries(tools)) {
		if (require(name + "/package.json").version !== pin) throw Error("Expected " + name + " " + pin);
	}
	const files = {};
	for (const name of sdkInputs) {
		const file = join(directory, name);
		if (!lstatSync(file).isFile()) throw Error("Expected a regular Spark SDK input " + name);
		const bytes = readFileSync(file);
		if (!bytes.length) throw Error("Empty Spark SDK input " + name);
		files[name] = { size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") };
	}
	const manifest = { schemaVersion: 1, sdkVersion, tools, files };
	writeFileSync(join(directory, "spark-sdk.json"), JSON.stringify(manifest, null, 2) + "\n");
	return manifest;
}
