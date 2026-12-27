import { spawnSync } from "node:child_process";
import {
	existsSync,
	lstatSync,
	mkdirSync,
	mkdtempSync,
	realpathSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, delimiter, dirname, join, resolve, sep } from "node:path";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";

if (process.platform !== "win32") {
	console.log("Skipping Windows native UI test on non-Windows host");
	process.exit(0);
}

const packageRoot = resolve(import.meta.dirname, "..");
const compilerEnvironment = msvcEnvironment();
const requireNativeWrapper = process.argv.includes("--require-native-wrapper");
const frameSchedulingDesktop = process.argv.includes("--frame-scheduling-desktop");
const source = join(
	packageRoot,
	"src",
	"native",
	"shared",
	"windows_ui_test.cpp",
);
const frameScheduleSource = join(
	packageRoot,
	"src",
	"native",
	"shared",
	"windows_ui_frame_schedule_test.cpp",
);

const temporaryRoot = realpathSync(tmpdir());
const temporaryDirectory = mkdtempSync(join(temporaryRoot, "electrobun-windows-ui-"));
const binary = join(temporaryDirectory, "windows-ui-test.exe");
const cleanupWaiter = new Int32Array(new SharedArrayBuffer(4));

function removeTemporaryDirectory(directory) {
	const target = resolve(directory);
	if (dirname(target).toLowerCase() !== temporaryRoot.toLowerCase()
		|| !basename(target).startsWith("electrobun-windows-ui-")
		|| lstatSync(target).isSymbolicLink()
		|| realpathSync(target).toLowerCase() !== target.toLowerCase()) {
		throw new Error("Windows UI cleanup escaped its temporary directory");
	}
	for (let attempt = 0; attempt < 20; attempt += 1) {
		try {
			rmSync(directory, { recursive: true, force: true });
			return;
		} catch (error) {
			const code = error?.code;
			if (!["EACCES", "EPERM", "EBUSY", "ENOTEMPTY"].includes(code)) {
				throw error;
			}
			if (attempt === 19) throw error;
			// Windows scanners can briefly retain a just-executed binary.
			Atomics.wait(cleanupWaiter, 0, 0, 50 * (attempt + 1));
		}
	}
}

function resolveNativeWrapper() {
	const explicitPath = process.env["ELECTROBUN_NATIVE_WRAPPER_DLL"];
	if (explicitPath) {
		const resolved = resolve(packageRoot, explicitPath);
		if (!existsSync(resolved)) {
			throw new Error(
				`ELECTROBUN_NATIVE_WRAPPER_DLL does not exist: ${resolved}`,
			);
		}
		return resolved;
	}

	const distWrapper = join(packageRoot, "dist", "libNativeWrapper.dll");
	const buildWrapper = join(
		packageRoot,
		"src",
		"native",
		"win",
		"build",
		"libNativeWrapper.dll",
	);
	const webView2Loader = join(packageRoot, "dist", "WebView2Loader.dll");
	if (!existsSync(webView2Loader)) return undefined;
	const nativeInputs = [
		join(packageRoot, "src", "native", "win", "nativeWrapper.cpp"),
		...[
			"pending_resize_queue.h",
			"retained_view_callback.h",
			"webview_html.cpp",
			"webview_html.h",
			"cef_asset_access.h",
			"windows_asar.h",
			"windows_asset_stream.h",
			"windows_dialog_options.h",
			"windows_notifications.h",
			"windows_dpi.h",
			"windows_hotkeys.h",
			"windows_resource_paths.h",
			"asset_read.h",
			"windows_ui_frame_schedule.h",
			"windows_utf.h",
		].map((name) => join(packageRoot, "src", "native", "shared", name)),
	];
	const sourceModified = Math.max(
		...nativeInputs.map((input) => statSync(input).mtimeMs),
	);
	for (const candidate of [distWrapper, buildWrapper]) {
		if (
			existsSync(candidate) &&
			statSync(candidate).mtimeMs >= sourceModified
		) {
			return candidate;
		}
	}
	return undefined;
}

function createUnicodeAsar(directory) {
	const zigAsar = join(
		packageRoot,
		"vendors",
		"zig-asar",
		process.arch,
		"zig-asar.exe",
	);
	if (!existsSync(zigAsar)) {
		throw new Error(`Vendored zig-asar was not found at ${zigAsar}`);
	}
	assertWindowsBinaryArchitecture(zigAsar, process.arch);
	const asarDirectory = join(
		directory,
		"\u8d44\u6e90-\u0434\u0430\u043d\u043d\u044b\u0435",
	);
	const sourceDirectory = join(asarDirectory, "source");
	const viewsDirectory = join(sourceDirectory, "views");
	mkdirSync(viewsDirectory, { recursive: true });
	writeFileSync(
		join(viewsDirectory, "index.html"),
		"ASAR Unicode resource: caf\u00e9 / \u6d4b\u8bd5",
		"utf8",
	);
	const asarPath = join(asarDirectory, "\u5e94\u7528.asar");
	const pack = spawnSync(zigAsar, ["pack", sourceDirectory, asarPath], {
		cwd: packageRoot,
		env: compilerEnvironment,
		stdio: "inherit",
	});
	if (pack.error) throw pack.error;
	if (pack.status !== 0) {
		throw new Error(`zig-asar fixture creation exited with ${pack.status ?? 1}`);
	}
	return asarPath;
}

try {
	const compile = spawnSync(
		"cl.exe",
		[
			"/nologo",
			"/std:c++20",
			"/EHsc",
			"/utf-8",
			"/DNOMINMAX",
			"/DUNICODE",
			"/D_UNICODE",
			"/UNDEBUG",
			source,
			frameScheduleSource,
			join(packageRoot, "src", "native", "shared", "windows_asar_test.cpp"),
			join(packageRoot, "src", "native", "shared", "pending_resize_queue_test.cpp"),
			join(packageRoot, "src", "native", "shared", "windows_hotkeys_test.cpp"),
			`/Fo${temporaryDirectory}${sep}`,
			`/Fe${binary}`,
			"ole32.lib",
			"user32.lib",
			"comctl32.lib",
		],
		{ cwd: packageRoot, env: compilerEnvironment, stdio: "inherit", windowsHide: true, timeout: 180_000 },
	);
	if (compile.error?.code === "ENOENT") {
		throw new Error(`Run this test in an MSVC developer environment targeting ${process.arch}.`, { cause: compile.error });
	}
	if (compile.error) throw compile.error;
	if (compile.status !== 0) {
		throw new Error(
			`Windows native UI test compilation exited with ${compile.status ?? 1}`,
		);
	}
	assertWindowsBinaryArchitecture(binary, process.arch);

	const nativeWrapper = resolveNativeWrapper();
	if (nativeWrapper) assertWindowsBinaryArchitecture(nativeWrapper, process.arch);
	const testArguments = nativeWrapper ? [nativeWrapper] : [];
	if (frameSchedulingDesktop) testArguments.push("--frame-scheduling-desktop");
	if (!nativeWrapper) {
		if (requireNativeWrapper) {
			throw new Error(
				"A current built native wrapper is required for integration coverage",
			);
		}
		console.log(
			"A current built native wrapper and WebView2 loader are unavailable; running helper coverage only",
		);
	}

	const pathKey =
		Object.keys(compilerEnvironment).find((key) => key.toLowerCase() === "path") ??
		"PATH";
	const dependencyDirectories = [
		...(nativeWrapper ? [dirname(nativeWrapper)] : []),
		join(packageRoot, "dist"),
	];
	const environment = {
		...compilerEnvironment,
		[pathKey]: [
			...dependencyDirectories,
			compilerEnvironment[pathKey] ?? "",
		].join(delimiter),
	};
	if (nativeWrapper) {
		environment["ELECTROBUN_TEST_ASAR_PATH"] =
			createUnicodeAsar(temporaryDirectory);
	}
	const test = spawnSync(binary, testArguments, {
		cwd: nativeWrapper ? dirname(nativeWrapper) : packageRoot,
		env: environment,
		stdio: "inherit",
		timeout: 20_000,
		killSignal: "SIGKILL",
	});
	if (test.error) throw test.error;
	if (test.status !== 0) {
		throw new Error(`Windows native UI test exited with ${test.status ?? 1}`);
	}
} finally {
	removeTemporaryDirectory(temporaryDirectory);
}
