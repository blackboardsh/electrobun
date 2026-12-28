// Run with the release job's ZIG and ZWASM_SRC. TEMPLATE_REPO may point to
// another checkout for the template sources. Pass individual slugs locally
// to focus on one or more scenes. The release run always uses the full list.
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { compile } from "../../package/src/browser/hop/compiler.js";

const here = fileURLToPath(new URL(".", import.meta.url));
const repo = resolve(here, "../..");
const templates = resolve(process.env.TEMPLATE_REPO || repo, "templates");
const { ZIG, ZWASM_SRC } = process.env;
if (!ZIG || !ZWASM_SRC) throw Error("Set ZIG and ZWASM_SRC to the pinned Zig executable and zwasm source directory");

const slugs = [
	"hello-world", "bun-ui", "wgpu-babylon", "drift-belt", "prism-break",
	"rally-club", "moonfall", "cursor-bunny", "multitab-browser", "light-garden",
];
const selected = process.argv.length > 2 ? process.argv.slice(2) : slugs;
for (const slug of selected) {
	if (!slugs.includes(slug)) throw Error("Unknown Spark template " + slug);
}

function sources(dir) {
	return Object.fromEntries(readdirSync(dir)
		.filter(name => name.endsWith(".ts") && !/\.(config|test)\.ts$/.test(name))
		.map(name => [name, readFileSync(join(dir, name), "utf8")]));
}

const tmp = mkdtempSync(join(tmpdir(), "spark-template-fuel-"));
try {
	// Use the runner's local path dependency and Thunder validators offline.
	for (const name of ["build.zig", "meter.zig"]) copyFileSync(join(here, name), join(tmp, name));
	copyFileSync(join(repo, "package/src/hop/native/build.zig.zon"), join(tmp, "build.zig.zon"));
	copyFileSync(join(repo, "package/src/sdks/zig/thunder.zig"), join(tmp, "thunder.zig"));
	symlinkSync(resolve(ZWASM_SRC), join(tmp, "zwasm"), "junction");
	execFileSync(resolve(ZIG), ["build", "-j1"], { cwd: tmp, stdio: "inherit" });

	const sdk = sources(join(repo, "package/src/sdks/hop"));
	const meter = join(tmp, "zig-out", "bin", process.platform === "win32" ? "meter.exe" : "meter");
	for (const slug of selected) {
		const name = "spark-" + slug;
		console.log("Testing", name);
		const files = sources(join(templates, name));
		const wasm = await compile(files, sdk, undefined, { native: true, optimize: true });
		const path = join(tmp, name + ".wasm");
		writeFileSync(path, wasm);
		// A fresh process also resets simulated host state between modules.
		execFileSync(meter, [path, slug === "bun-ui" ? "tasks" : "scene"], { stdio: "inherit" });
	}
} finally {
	rmSync(tmp, { recursive: true, force: true });
}
