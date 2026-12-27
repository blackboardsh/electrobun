import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Exercise actual passive grabs on a private X server without reserving
// shortcuts on the developer's desktop.
const hasXvfb = process.platform === "linux" && spawnSync("which", ["xvfb-run"]).status === 0;
test.skipIf(!hasXvfb)("X11 shortcuts wake on demand and release their GLib source", () => {
	const scratch = mkdtempSync(join(tmpdir(), "electrobun-shortcuts-"));
	try {
		const binary = join(scratch, "shortcuts-test");
		const root = join(import.meta.dirname, "../native/linux");
		const fixture = join(root, "tests/global_shortcuts_test.cpp");
		const implementation = join(root, "global_shortcuts.cpp");
		const flags = spawnSync("pkg-config", ["--cflags", "--libs", "glib-2.0", "x11"], {
			encoding: "utf8", timeout: 5_000,
		});
		expect(flags.status, flags.error?.message ?? flags.stderr).toBe(0);
		const compile = spawnSync(process.env["CXX"] || "c++", [
			"-std=c++17", "-Wall", "-Wextra", "-Werror", "-pthread",
			fixture, implementation, "-o", binary, ...flags.stdout.trim().split(/\s+/),
		], { encoding: "utf8", timeout: 30_000 });
		expect(compile.status, compile.error?.message ?? compile.stderr).toBe(0);
		const run = spawnSync("xvfb-run", ["-a", binary], {
			env: { ...process.env, G_DEBUG: "fatal-warnings" },
			encoding: "utf8", timeout: 10_000,
		});
		expect(run.status, run.error?.message ?? run.stderr).toBe(0);
		expect(run.stdout).toContain("PASS event-driven X11 global shortcuts");
	} finally {
		rmSync(scratch, { recursive: true, force: true });
	}
}, 50_000);
