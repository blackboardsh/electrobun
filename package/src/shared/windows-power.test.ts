import { test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

test.skipIf(process.platform !== "win32")("Windows power state, notifications and mock request ownership", () => {
	const root = join(import.meta.dir, "../..");
	const cwd = mkdtempSync(join(realpathSync.native(tmpdir()), "electrobun-power-"));
	try {
		const executable = join(cwd, "power.exe");
		compileNativeCppHarness({ root, source: join(root, "src/native/win/power_test.cpp"), executable });
		const options = { cwd, stdio: "inherit" as const, windowsHide: true, timeout: 90_000 };
		execFileSync(executable, [], options);
	} finally {
		rmSync(cwd, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
	}
}, 390_000);
