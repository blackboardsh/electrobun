import { join } from "node:path";

// Keep CMake independent of the elevated Visual Studio bootstrapper. In
// particular, no PowerShell or VS installer should start for CMake alone.
export function installWindowsDeps(missing, run) {
	if (missing.includes("visual-studio")) {
		run("powershell", [
			"-ExecutionPolicy", "Bypass", "-NoProfile", "-File",
			join(process.cwd(), "scripts", "install-windows-deps.ps1"),
			"-VisualStudioOnly",
		]);
	}
	if (missing.includes("cmake")) {
		run("winget", [
			"install", "--id", "Kitware.CMake", "-e",
			"--accept-package-agreements", "--accept-source-agreements",
		]);
	}
}
