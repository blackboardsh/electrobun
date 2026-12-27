import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { stageZigSdk } from "./stage-zig-sdk.mjs";

export function project(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun sdk "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const sdk = join(root, ".hutch/devkit/zig-sdk");
	const native = join(sdk, "spark-native");
	mkdirSync(native, { recursive: true });
	writeFileSync(join(native, "ui.inc"), "stale shader");
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	return { root, sdk, native, wgsl: join(sdk, "ui/render/ui.wgsl") };
}

export const shaders = [
	["shader.py", "ui.inc"],
	["component_linux_shader.py", "component_linux_shader.inc"],
	["component_windows_shader.py", "component_windows_shader.inc"],
];
