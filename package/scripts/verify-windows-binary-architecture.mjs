import { pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { validateWindowsReleaseArchitecture } from "./windows-binary-architecture.mjs";

export function verifyWindowsBinaryArchitecture(args) {
	const [target, ...roots] = args;
	const arch = target?.match(/^--arch=(x64|arm64)$/)?.[1];
	if (!arch || roots.length === 0 || roots.some(root => root.startsWith("--"))) {
		throw new Error("Usage: verify-windows-binary-architecture.mjs --arch=x64|arm64 <directory> [...directory]");
	}
	return roots.map(root => {
		const count = validateWindowsReleaseArchitecture(root, arch);
		if (count === 0) throw new Error(`No Windows executables or DLLs found: ${root}`);
		return { root, arch, count };
	});
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
	try {
		for (const { root, arch, count } of verifyWindowsBinaryArchitecture(process.argv.slice(2))) {
			console.log(`Verified ${count} Windows ${arch} executables and DLLs: ${root}`);
		}
	} catch (error) {
		console.error(error.message);
		process.exitCode = 1;
	}
}
