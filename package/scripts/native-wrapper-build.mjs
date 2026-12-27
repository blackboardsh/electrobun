import { join, parse } from "node:path";

// Keep native compile, link, cleanup and Windows fixture freshness on the
// same source list. Paths are relative to src/native. The largest unit is
// first so it can overlap the smaller independent compilations.
const shared = ["shared/webview_html.cpp", "shared/wgpu_cube.cpp", "shared/wgpu_request.cpp",
	"shared/wgpu_readback.cpp", "shared/wgpu_status.cpp"];

/** @param {string} target @param {string[]} files */
function plan(target, files) {
	const extension = target === "win" ? "obj" : "o";
	const units = [...files, ...shared].map(file => ({
		file,
		source: "src/native/" + file,
		object: `src/native/${target}/build/${parse(file).name}.${extension}`,
	}));
	return { units, objects: units.map(unit => unit.object) };
}

export const linuxWrapper = plan("linux", [
	"linux/nativeWrapper.cpp",
	"linux/global_shortcuts.cpp",
	"linux/wayland_screen_capture.cpp",
	"linux/wayland_pipewire_capture.cpp",
]);
export const macosWrapper = plan("macos", ["macos/nativeWrapper.mm", "macos/ui_text.cpp"]);
export const windowsWrapper = plan("win", ["win/nativeWrapper.cpp"]);

// Keep evidence out of compile_flags.txt, devkits and local editor builds.
// MSVC writes JSON for each translation unit to an existing directory.
/** @param {string | undefined} directory @param {string} [object] */
export function wrapperTraceFlags(directory, object) {
	if (!directory) return [];
	if (!object) return ["/sourceDependencies", directory];
	const { name, base } = parse(object);
	return ["-MMD", "-MF", join(directory, name + ".d"), "-MT", base];
}

/**
 * On macOS and Linux, overlap at most one small compiler with the
 * platform wrapper. MSVC receives the full source list in one invocation.
 * @param {ReturnType<typeof plan>} wrapper
 * @param {number} parallelism
 * @param {(unit: typeof wrapper.units[number]) => Promise<void>} compile
 */
export async function compileWrapper(wrapper, parallelism, compile) {
	const { units } = wrapper;
	const lanes = parallelism >= 2
		? [units.slice(0, 1), units.slice(1)]
		: [units];
	const failures = [];
	await Promise.all(lanes.map(async (lane) => {
		for (const unit of lane) {
			if (failures.length) return;
			try {
				await compile(unit);
			} catch (error) {
				// Stop launching jobs. Both lanes must finish before callers can
				// clean up, retry, or reuse any of these output files.
				failures.push(error);
				return;
			}
		}
	}));
	if (failures.length === 1) throw failures[0];
	if (failures.length > 1) throw new AggregateError(failures, "Both native wrapper compilers failed");
}
