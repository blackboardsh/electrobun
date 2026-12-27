import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

test.skipIf(process.platform !== "linux")("Linux credentials use the worker-only Secret Service API", () => {
	const scratch = mkdtempSync(join(tmpdir(), "electrobun-secret-test-"));
	try {
		const binary = join(scratch, "mock-service");
		const source = join(import.meta.dirname, "../native/linux/tests/secret_service_test.cpp");
		const flags = spawnSync("pkg-config", ["--cflags", "--libs", "gio-2.0"], {
			encoding: "utf8", timeout: 5_000,
		});
		expect(flags.status, flags.error?.message ?? flags.stderr).toBe(0);
		const compile = spawnSync(process.env["CXX"] || "c++", [
			"-std=c++17", "-Wall", "-Wextra", "-Werror", "-pthread", source, "-o", binary, "-ldl",
			...flags.stdout.trim().split(/\s+/),
		], { encoding: "utf8", timeout: 30_000 });
		expect(compile.status, compile.error?.message ?? compile.stderr).toBe(0);
		// The optional libsecret check replaces the disabled session bus with its own mock.
		const run = spawnSync(binary, [], {
			env: { PATH: "/usr/bin:/bin", HOME: scratch, XDG_RUNTIME_DIR: scratch, G_DEBUG: "fatal-warnings",
				DBUS_SESSION_BUS_ADDRESS: "unix:path=/dev/null" },
			encoding: "utf8", timeout: 10_000,
		});
		expect(run.status, run.error?.message ?? run.stderr).toBe(0);
		expect(run.stdout).toBe("PASS mock Secret Service\n");
		expect(run.stderr).toBe("");
	} finally {
		rmSync(scratch, { recursive: true, force: true });
	}
}, 50_000);
