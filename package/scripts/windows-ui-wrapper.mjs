import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";

import { windowsWrapper } from "./native-wrapper-build.mjs";

// All translation units in build.ts contribute to libNativeWrapper.dll.
// Follow local quoted includes even inside conditional blocks. The SDK and
// vendor include directories come from MSVC and the /I flags, respectively.
export function windowsWrapperInputs(nativeRoot) {
	const inputs = new Set(windowsWrapper.units.map(({ file }) => join(nativeRoot, file)));
	for (const file of inputs) {
		const source = readFileSync(file, "utf8").replace(/\\\r?\n/g, "");
		for (const [, name] of source.matchAll(/^\s*#\s*(?:include|import)\s*"([^"\r\n]+)"/gm)) {
			const relative = name.replaceAll("\\", "/");
			const target = resolve(dirname(file), relative);
			// A local file takes precedence over the CEF and Dawn include roots.
			if (/^(?:include|dawn)\//.test(relative) && !existsSync(target)) continue;
			inputs.add(target);
		}
	}
	return inputs;
}

export function resolveWindowsUiWrapper(packageRoot, explicitPath) {
	// A caller can supply an installed archive with no local sources or
	// checkout timestamps. The runner still checks the binary architecture.
	if (explicitPath) {
		const dll = resolve(packageRoot, explicitPath);
		if (!existsSync(dll)) throw new Error(`ELECTROBUN_NATIVE_WRAPPER_DLL does not exist: ${dll}`);
		return dll;
	}

	const dist = join(packageRoot, "dist");
	if (!existsSync(join(dist, "WebView2Loader.dll"))) return undefined;
	const native = join(packageRoot, "src", "native");
	const candidates = [
		join(dist, "libNativeWrapper.dll"),
		join(native, "win", "build", "libNativeWrapper.dll"),
	].filter(existsSync);
	if (!candidates.length) return undefined;

	let newest = -Infinity;
	for (const input of windowsWrapperInputs(native)) newest = Math.max(newest, statSync(input).mtimeMs);
	return candidates.find(file => statSync(file).mtimeMs >= newest);
}
