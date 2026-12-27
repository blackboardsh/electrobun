import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// Naga emits portable source text. Consumers compile it for the actual device
// and retain the CPU presenter if the graphics API isn't available.
const version = "30.0.2";
const python = process.platform === "win32" ? "python" : "python3";
export const shaders = [
	["shader.py", "ui.inc"],
	["component_linux_shader.py", "component_linux_shader.inc"],
	["component_windows_shader.py", "component_windows_shader.inc"],
];

function header(wgsl, generator, source) {
	for (const entry of ["vs_main", "fs_main", "vs_fullscreen", "fs_backdrop"]) {
		if (source.length < 1024 || !source.includes(entry)) throw Error("Incomplete GPU UI shader " + generator);
	}
	return stamp(wgsl, generator, source);
}

function stamp(wgsl, generator, source) {
	const digest = createHash("sha256").update(readFileSync(wgsl)).update("\0")
		.update(readFileSync(generator)).update("\0").update(source).digest("hex");
	return Buffer.concat([Buffer.from("// naga-cli " + version + " sha256 " + digest + "\n"), source]);
}

// A Kitchen fixture travels with the CI artifact but never enters the SDK.
// Keep local test runs independent of the release artifact.
export function compileRayFixture(ray, path) {
	const generator = join(ray, "compile.py");
	const wgsl = join(ray, "query.wgsl");
	execFileSync(python, [generator, wgsl, "--spark", path], { timeout: 30000 });
	writeFileSync(path, stamp(wgsl, generator, readFileSync(path)));
}

export function readRayFixture(ray, path) {
	if (!lstatSync(path).isFile()) throw Error("Expected regular ray fixture " + path);
	const bytes = readFileSync(path);
	const source = bytes.subarray(bytes.indexOf(10) + 1);
	if (!bytes.equals(stamp(join(ray, "query.wgsl"), join(ray, "compile.py"), source))) {
		throw Error("Stale Spark ray fixture " + path);
	}
	return source.toString("utf8");
}

export function generateSparkShaders(native, wgsl, out) {
	const naga = process.env.NAGA || "naga";
	const actual = execFileSync(naga, ["--version"], { encoding: "utf8" }).trim();
	if (actual !== version) throw Error("Expected naga-cli " + version + ", found " + actual);
	const work = mkdtempSync(join(tmpdir(), "spark-shaders-"));
	try {
		mkdirSync(out, { recursive: true });
		for (const [script, name] of shaders) {
			const generator = join(native, script);
			execFileSync(python, [generator, work, wgsl], { env: { ...process.env, NAGA: naga }, stdio: "inherit" });
			const source = readFileSync(join(work, name));
			writeFileSync(join(out, name), header(wgsl, generator, source));
		}
	} finally {
		rmSync(work, { recursive: true, force: true });
	}
}

export function stageSparkShaders(sdk, input) {
	const native = join(sdk, "spark-native");
	const wgsl = join(sdk, "ui/render/ui.wgsl");
	const out = join(native, "shaders");
	if (!input) generateSparkShaders(native, wgsl, out);
	mkdirSync(out, { recursive: true });
	for (const [script, name] of shaders) {
		const path = join(input || out, name);
		if (!lstatSync(path).isFile()) throw Error("Expected regular shader file " + path);
		const bytes = readFileSync(path);
		const source = bytes.subarray(bytes.indexOf(10) + 1);
		if (!bytes.equals(header(wgsl, join(native, script), source))) throw Error("Stale GPU UI shader " + path);
		if (input) writeFileSync(join(out, name), bytes);
	}
	return shaders.map(([, name]) => "spark-native/shaders/" + name);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	const src = fileURLToPath(new URL("../src", import.meta.url));
	if (!process.argv[2]) throw Error("Expected an output directory for the GPU UI shaders");
	generateSparkShaders(join(src, "hop/native"), join(src, "ui-core/src/render/ui.wgsl"), resolve(process.argv[2]));
	compileRayFixture(join(src, "hop/native/ray"), resolve(process.argv[2], "ray-query.ts"));
}
