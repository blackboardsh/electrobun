import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";

if (process.platform !== "darwin") {
	console.log("SKIP: native overlay clipping requires macOS");
	process.exit(0);
}
const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const scratch = mkdtempSync(join(tmpdir(), "electrobun-overlay-clipping-"));
function run(command, args, options = {}) {
	const result = spawnSync(command, args, { cwd: packageRoot, stdio: "inherit", timeout: 120_000, ...options });
	if (result.error) throw result.error;
	if (result.status !== 0) throw new Error(`${command} failed (${result.status ?? result.signal})`);
}
try {
	run(selectHutchBinary(), ["-e", `
		const result = await Bun.build({ entrypoints: [process.env.ELECTROBUN_OVERLAY_FIXTURE],
			outdir: process.env.ELECTROBUN_OVERLAY_OUTPUT, naming: "fixture.js", target: "browser", format: "iife" });
		if (!result.success) { console.error(result.logs); process.exit(1); }
	`], { env: { ...process.env, HUTCH_RUNTIME: "bun", HUTCH_NO_UPDATE_CHECK: "1",
		ELECTROBUN_OVERLAY_FIXTURE: join(packageRoot, "scripts/fixtures/overlay-clipping.ts"),
		ELECTROBUN_OVERLAY_OUTPUT: scratch } });
	const binary = join(scratch, "overlay-clipping");
	run("xcrun", ["clang++", "-std=c++20", "-fobjc-arc", "-fblocks", "-framework", "Cocoa",
		"-framework", "WebKit", "-framework", "QuartzCore", "src/native/macos/overlay_clipping.test.mm", "-o", binary]);
	run(binary, [join(scratch, "fixture.js")]);
} finally {
	rmSync(scratch, { recursive: true, force: true });
}
