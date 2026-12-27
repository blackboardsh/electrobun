import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { bundleSpark } from "../src/hop/native/spark-bundle.mjs";

const wasm = Buffer.from("0061736d01000000", "hex");
function input(t, os, arch) {
	const devkit = mkdtempSync(join(tmpdir(), "spark kit "));
	t.after(() => rmSync(devkit, { recursive: true, force: true }));
	const resources = join(devkit, "resources");
	mkdirSync(join(resources, "app/views"), { recursive: true });
	writeFileSync(join(resources, "main.wasm"), wasm);
	writeFileSync(join(resources, "app/views/page.wasm"), wasm);
	writeFileSync(join(devkit, "native-devkit.json"), JSON.stringify({
		product: { name: "electrobun", version: "2.0.0" }, target: { os, arch },
	}));
	const exe = os === "win" ? ".exe" : "";
	const ext = os === "win" ? ".dll" : os === "linux" ? ".so" : ".dylib";
	const files = ["hop", "hop-ui", "hop-fast", "hop-ui-fast", "launcher", "bspatch", "zig-zstd"].map(f => f + exe);
	files.push("libNativeWrapper" + ext, (exe ? "" : "lib") + "ElectrobunCore" + ext, "libasar" + ext);
	if (exe) files.push("WebView2Loader.dll", "d3dcompiler_47.dll");
	for (const file of files) writeFileSync(join(devkit, file), file);
	mkdirSync(join(devkit, "spark-aot"));
	// Only the release matrix compiles machine code. Record the requested
	// target in place of the guest for this offline packaging check.
	writeFileSync(join(devkit, "spark-aot/compile.mjs"), `
		import { readFileSync, writeFileSync } from "node:fs";
		import assert from "node:assert/strict";
		const value = flag => process.argv[process.argv.indexOf(flag) + 1];
		assert.equal(readFileSync(value("--wasm")).toString("hex"), "0061736d01000000");
		writeFileSync(value("--out"), value("--target"));
	`);
	const options = { devkit, resources, name: "Hello Spark", version: "1.0.0", identifier: "test.spark" };
	return { options, exe, ext };
}

for (const os of ["linux", "macos", "win"]) for (const arch of ["arm64", "x64"]) {
	test(os + "-" + arch + " bundles only the selected Spark guest", t => {
		const { options, exe, ext } = input(t, os, arch);
		for (const thunder of [false, true]) for (const optimize of [undefined, "releaseFast"]) {
			const fast = optimize === "releaseFast";
			const output = join(options.devkit, String(thunder) + optimize);
			const folder = bundleSpark({ ...options, output, thunder, optimize });
			const root = os === "macos" ? join(folder, "Contents") : folder;
			const bin = join(root, os === "macos" ? "MacOS" : "bin");
			const build = JSON.parse(readFileSync(join(root, "Resources/build.json"), "utf8"));
			assert.equal(build.buildEnvironment, "dev");
			assert.equal(build.managedUpdateControls, undefined);
			const guest = join(bin, "spark-guest" + ext);
			assert.equal(readFileSync(join(bin, "spark" + exe), "utf8"), (thunder ? "hop" : "hop-ui") + (fast ? "-fast" : "") + exe);
			assert.equal(existsSync(guest), fast);
			assert.equal(existsSync(join(root, "Resources/main.wasm")), !fast);
			assert.deepEqual(readFileSync(join(root, "Resources/app/views/page.wasm")), wasm);
			if (fast) assert.equal(readFileSync(guest, "utf8"), (os === "win" ? "windows" : os) + "-" + arch);
		}
	});
}
test("invalid modes and incomplete fast kits never silently ship an interpreter", t => {
	const { options } = input(t, "linux", "arm64");
	const build = optimize => bundleSpark({ ...options, output: join(options.devkit, "release"), optimize });
	assert.throws(() => build("fast"), /Invalid Spark optimization/);
	rmSync(join(options.devkit, "hop-fast"));
	assert.throws(() => build("releaseFast"), /Missing runtime file hop-fast/);
});
