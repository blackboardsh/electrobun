import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const hasXvfb = process.platform === "linux" && spawnSync("which", ["xvfb-run"]).status === 0;

test.skipIf(!hasXvfb)("WebKitGTK reports document lifecycle and enforces the sandbox navigation guard", () => {
	const scratch = mkdtempSync(join(tmpdir(), "electrobun-webkit-lifecycle-"));
	try {
		const binary = join(scratch, "lifecycle-test");
		const fixture = join(import.meta.dirname, "../native/linux/tests/webkit_lifecycle_test.cpp");
		const flags = spawnSync("pkg-config", ["--cflags", "--libs", "webkit2gtk-4.1"], {
			encoding: "utf8", timeout: 5_000,
		});
		expect(flags.status, flags.error?.message ?? flags.stderr).toBe(0);
		const compile = spawnSync(process.env["CXX"] || "c++", [
			"-std=c++17", "-Wall", "-Wextra", "-Werror", fixture, "-o", binary,
			...flags.stdout.trim().split(/\s+/),
		], { encoding: "utf8", timeout: 30_000 });
		expect(compile.status, compile.error?.message ?? compile.stderr).toBe(0);
		const run = spawnSync("xvfb-run", ["-a", binary], {
			env: {
				...process.env, HOME: scratch, XDG_RUNTIME_DIR: scratch,
				XDG_DATA_HOME: join(scratch, "data"), XDG_CACHE_HOME: join(scratch, "cache"),
				XDG_CONFIG_HOME: join(scratch, "config"), GSETTINGS_BACKEND: "memory",
				G_DEBUG: "fatal-warnings", GTK_USE_PORTAL: "0", GDK_BACKEND: "x11", NO_AT_BRIDGE: "1",
				WEBKIT_DISABLE_DMABUF_RENDERER: "1", LIBGL_ALWAYS_SOFTWARE: "1",
			},
			encoding: "utf8", timeout: 45_000,
		});
		expect(run.status, run.error?.message ?? run.stderr).toBe(0);
		expect(run.stdout).toContain("PASS WebKitGTK main-document lifecycle and navigation guard");
	} finally {
		rmSync(scratch, { recursive: true, force: true });
	}
}, 85_000);
