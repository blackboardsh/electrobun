// Both Linux libraries link these same objects. Keep compilation and CEF
// version cleanup in sync when extracting another native implementation.
const linuxWrapperUnits = [
	"nativeWrapper",
	"global_shortcuts",
	"wayland_screen_capture",
	"wayland_pipewire_capture",
].map((name) => ({
	source: `src/native/linux/${name}.cpp`,
	object: `src/native/linux/build/${name}.o`,
}));
linuxWrapperUnits.push({
	source: "src/native/shared/webview_html.cpp",
	object: "src/native/linux/build/webview_html.o",
});
export const linuxWrapperObjects = linuxWrapperUnits.map(({ object }) => object);

// The WebKit/CEF translation unit dominates compile time and memory. Overlap
// it with just one other compiler, even on large hosts.
export async function compileLinuxWrapper(
	parallelism: number,
	compile: (unit: (typeof linuxWrapperUnits)[number]) => Promise<void>,
): Promise<void> {
	const lanes = parallelism >= 2
		? [linuxWrapperUnits.slice(0, 1), linuxWrapperUnits.slice(1)]
		: [linuxWrapperUnits];
	const failures: unknown[] = [];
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
	if (failures.length > 1) throw new AggregateError(failures, "Both Linux wrapper compilers failed");
}
