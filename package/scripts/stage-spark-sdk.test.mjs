import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fullSDK } from "../src/browser/hop/sdk-files.js";
import { sdkInputs, stageSparkSdk } from "./stage-spark-sdk.mjs";

const require = createRequire(new URL("../src/browser/hop/package.json", import.meta.url));
const kit = process.env.SPARK_BROWSER_OUT;
const hash = bytes => createHash("sha256").update(bytes).digest("hex");
function fixture(t) {
	const folder = mkdtempSync(join(tmpdir(), "portable spark "));
	t.after(() => rmSync(folder, { recursive: true, force: true }));
	return folder;
}

test("the portable SDK manifest is deterministic and requires every component input", (t) => {
	const out = fixture(t);
	mkdirSync(join(out, "components"));
	for (const name of sdkInputs) writeFileSync(join(out, name), name);
	const first = stageSparkSdk(out);
	const raw = readFileSync(join(out, "spark-sdk.json"), "utf8");
	assert.deepEqual(JSON.parse(raw), first);
	assert.deepEqual(stageSparkSdk(out), first);
	assert.equal(readFileSync(join(out, "spark-sdk.json"), "utf8"), raw);
	assert.equal(raw.includes(out), false);
	writeFileSync(join(out, "ui.wasm"), "");
	assert.throws(() => stageSparkSdk(out), /Empty Spark SDK input ui.wasm/);
	rmSync(join(out, "ui.ts"));
	assert.throws(() => stageSparkSdk(out), /ui\.ts/);
});

// Copy only the published inputs into an isolated consumer. This also checks
// that its compiler and bundler never need an Electrobun source directory.
test("the release kit builds a guest and its browser host from the manifest alone", { skip: !kit }, t => {
	const project = fixture(t);
	const manifest = JSON.parse(readFileSync(join(kit, "spark-sdk.json")));
	assert.equal(manifest.schemaVersion, 1);
	assert.equal(manifest.sdkVersion, JSON.parse(readFileSync(new URL("../package.json", import.meta.url))).version);
	assert.deepEqual(Object.keys(manifest.files), sdkInputs);
	for (const tool of ["assemblyscript", "esbuild"]) {
		assert.equal(manifest.tools[tool], require(tool + "/package.json").version);
	}
	for (const file of sdkInputs) {
		const source = join(kit, file), dest = join(project, "sdk", file);
		const bytes = readFileSync(source);
		assert.deepEqual(manifest.files[file], { size: bytes.length, sha256: hash(bytes) });
		mkdirSync(dirname(dest), { recursive: true });
		copyFileSync(source, dest);
	}
	assert.ok(WebAssembly.validate(readFileSync(join(project, "sdk/ui.wasm"))));
	for (const name of fullSDK) assert.ok(manifest.files[name], name);
	writeFileSync(join(project, "main.ts"), `
import { h } from "./sdk/ui"
import { packetPointer, packetLength, reconcile } from "./sdk/reconcile"
export function frame(): usize {
  reconcile(h("div", "greeting", "Hello Spark"))
  return packetPointer()
}
export function length(): i32 { return packetLength() }
`);
	const asc = join(dirname(require.resolve("assemblyscript/package.json")), "bin/asc.js");
	execFileSync(process.execPath, [asc, "main.ts", "--exportRuntime", "--bindings", "raw", "-Oz", "-o", "guest.wasm"], { cwd: project });
	const guest = new WebAssembly.Module(readFileSync(join(project, "guest.wasm")));
	const { exports } = new WebAssembly.Instance(guest, { env: { abort() { throw Error("guest aborted"); } } });
	assert.ok(WebAssembly.Module.exports(guest).some(e => e.name === "__pin"));
	const start = exports.frame();
	const packet = new DataView(exports.memory.buffer, start, exports.length());
	assert.equal(packet.getUint32(0, true), 0x31505344);
	assert.equal(packet.getUint32(4, true), packet.byteLength);
	assert.ok(packet.getUint32(8, true) > 0);
	exports.frame();
	assert.equal(exports.length(), 12);
	require("esbuild").buildSync({
		absWorkingDir: project, write: false, bundle: true, platform: "browser", format: "esm",
		stdin: { resolveDir: project, contents: `
			export { instantiate } from "./guest.js"
			export { mountSpark, loadUI } from "./sdk/components/spark.js"
			export { Terminal } from "./sdk/components/terminal.js"
		` },
	});
});
