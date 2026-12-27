import { copyFileSync, cpSync, mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";

// Hutch projects the entire zig-sdk tree. Keep every target available to
// cross builds, without copying the native runtime's build caches or tests.
export const componentFiles = [
	"component_build.zig",
	"component_presenter.zig",
	"component_vm.zig",
	"aot/component_vm.zig",
	"aot/guest.zig",
	"software.h",
	"bitmap.h",
	"component_presenter.mm",
	"component_metal.h",
	"component_bitmap.h",
	"component_backdrop.h",
	"shader.py",
	"component_linux.cpp",
	"component_linux_gl.h",
	"component_linux_shader.py",
	"component_windows.cpp",
	"component_windows_frame.h",
	"component_windows_shader.py",
	"d3d12_backend.h",
];

export function stageZigSdk(src, sdk) {
	const components = join(sdk, "spark-native");
	rmSync(components, { recursive: true, force: true });
	mkdirSync(join(components, "aot"), { recursive: true });
	copyFileSync(join(src, "sdks/zig/electrobun.zig"), join(sdk, "electrobun.zig"));
	// The UI module owns the single WGSL source used by all presenters.
	cpSync(join(src, "ui-core/src"), join(sdk, "ui"), { recursive: true, force: true });
	for (const file of componentFiles) {
		copyFileSync(join(src, "hop/native", file), join(components, file));
	}
}
