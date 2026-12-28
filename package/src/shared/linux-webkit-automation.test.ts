import { describe, expect, it } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const packageRoot = join(import.meta.dirname, "..");
const launcher = readFileSync(
	join(packageRoot, "launcher/main.zig"),
	"utf8",
);
const launcherAutomation = readFileSync(
	join(packageRoot, "launcher/automation.zig"),
	"utf8",
);
const nativeWrapper = readFileSync(
	join(packageRoot, "native/linux/nativeWrapper.cpp"),
	"utf8",
);

describe("Linux WebKitGTK automation contract", () => {
	it("requires the exact launcher opt-in and keeps it out of app argv", () => {
		expect(launcherAutomation).toContain('launcher_flag = "--automation"');
		expect(launcherAutomation).toContain(
			'std.mem.eql(u8, arg, launcher_flag)',
		);
		expect(launcher).toContain("automation.requested(launcher_args)");
		expect(launcher).toContain(
			'try env_map.put(automation.environment_variable, "1")',
		);
		expect(launcher).toContain(
			"automation.private_inspector_server_environment_variable",
		);
		expect(launcher).toContain(
			"env_map.swapRemove(automation.inspector_server_environment_variable)",
		);
		expect(launcher).not.toContain("argv = launcher_args");
	});

	it("enables one selected context and returns a controlled target", () => {
		expect(nativeWrapper).toContain(
			'kWebKitAutomationEnvironment = "ELECTROBUN_WEBKIT_AUTOMATION"',
		);
		expect(nativeWrapper).toContain('strcmp(value, "1") == 0');
		expect(nativeWrapper).toContain(
			'setenv("WEBKIT_INSPECTOR_SERVER", server, 1)',
		);
		expect(nativeWrapper).toContain(
			"unsetenv(kWebKitAutomationInspectorServerEnvironment)",
		);
		expect(nativeWrapper).toContain(
			"if (!g_webKitAutomationContext)",
		);
		expect(nativeWrapper).toContain(
			"return context == g_webKitAutomationContext;",
		);
		expect(nativeWrapper).toContain(
			'"is-controlled-by-automation", isControlledByAutomation ? TRUE : FALSE',
		);
		expect(nativeWrapper).toContain('"automation-started"');
		expect(nativeWrapper).toContain('"create-web-view"');
		expect(nativeWrapper).toContain(
			"webkit_automation_session_set_application_info(session, info)",
		);
		expect(nativeWrapper).toContain(
			"webkit_web_view_is_controlled_by_automation(g_webKitAutomationTarget)",
		);
		expect(nativeWrapper).toContain(
			"webkit_web_context_set_automation_allowed(context, TRUE)",
		);
	});
});

it.skipIf(process.platform !== "linux")("Linux WebKit asset streams own their data through close", () => {
	const scratch = mkdtempSync(join(tmpdir(), "electrobun-view-asset-"));
	try {
		const source = join(packageRoot, "native/linux/tests/view_asset_test.cpp");
		const binary = join(scratch, "view-asset");
		const flags = spawnSync("pkg-config", ["--cflags", "--libs", "gio-2.0"], {
			encoding: "utf8", timeout: 5_000,
		});
		expect(flags.status, flags.error?.message ?? flags.stderr).toBe(0);
		const compile = spawnSync(process.env["CXX"] || "c++", [
			"-std=c++17", "-Wall", "-Wextra", "-Werror", source, "-o", binary,
			...flags.stdout.trim().split(/\s+/),
		], { encoding: "utf8", timeout: 30_000 });
		expect(compile.status, compile.error?.message ?? compile.stderr).toBe(0);
		const run = spawnSync(binary, [], {
			cwd: scratch, env: { ...process.env, G_DEBUG: "fatal-warnings" },
			encoding: "utf8", timeout: 10_000,
		});
		expect(run.status, run.error?.message ?? run.stderr).toBe(0);
	} finally {
		rmSync(scratch, { recursive: true, force: true });
	}
}, 50_000);
