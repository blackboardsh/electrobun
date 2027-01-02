// Advisory only. Read two Git trees, never import or run their code. See test-impact.md.
import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import path from "node:path/posix";
import { pathToFileURL } from "node:url";

const src = "package/src/";
const native = src + "native/";
const platforms = ["linux", "macos", "win"];
const source = /\.(?:[mc]|mm|cc|cpp|h|hpp|inc|zig|wgsl|[mc]?[jt]sx?|rs|go|odin|py|sh)$/;
// Load only known shared fixtures, without exempting them from policy fallback.
const resourceRoutes = src + "sdks/zig/resource-routes.txt";
const packageManifest = "package/package.json";
const dataFixtures = new Set([src + "sdks/zig/sidecar-protocol-v1.json", src + "config/fixtures/sidecars.json", resourceRoutes]);
const fixture = /(?:[._]test\.|\/test[-.])/;
const unitFixture = /\.(?:test|spec)\.[cm]?[jt]sx?$/;
const unitTask = /^\s*["']test:unit["']\s*:\s*([`"'])([^\r\n]+?)\1/m;
const nativeRoot = /^(linux|macos|win)\/(?:nativeWrapper|global_shortcuts|cef_loader|cef_process_helper_\w+|wayland_(?:pipewire|screen)_capture)\.(?:cpp|mm|cc)$/;
const abi = /^(?:core\/(?:main|api|sidecar_abi|webview_lifecycle|file_drag|operation_wake)\.zig|sdks\/(?:main\/proc\/native\.ts|(?:go|rust|odin|zig)\/electrobun\.\w+)|native\/shared\/callbacks\.h)$/;

// These components are assembled or discovered at runtime, without a direct import.
// Track logical artifacts separately from paths that exist in the Git tree.
const preload = src + "preload/.generated/compiled.ts";
const installerTest = src + "extractor/normal-installer.integration.test.mjs";
const deltaTest = src + "extractor/headless-installer.integration.test.mjs";
const sparkSurface = src + "browser/hop/test-surface.mjs";
const coreSurface = src + "browser/hop/test-core-surface.mjs";
const sparkSidecars = src + "hop/native/test-sidecars.mjs";
const sparkSidecarContract = src + "hop/native/test-sidecars.test.mjs";
const sparkLinger = src + "hop/native/fixture/sidecar/linger.ts";
const portableSidecarInputs = [sparkLinger, src + "sdks/hop/starter/icon.ico", src + "sdks/main/__tests__/sidecar-rpc.app.ts"];
const ownerProbe = src + "core/test-sidecar-owner.py";
// The original packaged witness only runs on macOS. A portable runner
// adds both the Bun cancellation fixture and the staged bundle verifier.
const portableSidecars = files => files.has(sparkSidecarContract) || files.has(sparkLinger);
const sparkCompact = "package/scripts/test-spark-compact.mjs";
const compactDir = src + "hop/native/compact/";
const compactAbi = compactDir + "host_test.cpp";
const crossWorkflow = ".github/workflows/spark-cross-bundle.yml";
const crossRunner = "scripts/accept-spark-bundles.mjs";
const compactPlatforms = new Map([
	[compactDir + "macos.mm", ["macos"]], [compactDir + "windows.cpp", ["win"]],
	[compactDir + "linux.cpp", ["linux"]], [compactDir + "render.cpp", ["linux", "win"]],
]);
const sparkWorker = src + "hop/native/test-worker.mjs";
const desktopRelaunch = "package/scripts/desktop-relaunch.test.mjs";
const sparkRelaunch = src + "hop/native/test-relaunch.mjs";
const sparkKitchen = "scripts/test-spark-kitchen.mjs";
const sparkRays = "scripts/test-spark-rays.mjs";
const macSparkUpdates = "package/scripts/test-spark-updates-macos.mjs";
const linuxSparkMenu = src + "hop/native/test-managed-updates-linux.sh";
const metalPresenters = src + "hop/native/test-macos-presenters.sh";
const nativePresenters = src + "hop/native/test-presenters.mjs";
const exposureDir = src + "hop/native/fixture/exposure/";
const x11Exposure = exposureDir + "check.sh";
const presenterPlatforms = new Map([
	[src + "hop/native/component_linux_test.cpp", "linux"],
	[src + "hop/native/component_windows_test.cpp", "win"],
]);
const stageSdk = "package/scripts/stage-zig-sdk.mjs";
const stageSdkTest = "package/scripts/stage-zig-sdk.test.mjs";
const vmGuest = src + "hop/native/fixture/component-vm/fixture.wasm";
const vmTest = src + "hop/native/component_vm_test.zig";
const stageShaders = "package/scripts/stage-spark-shaders.mjs";
const shaderTest = "package/scripts/stage-spark-shaders.test.mjs";
const spirv = src + "hop/native/spirv.py";
const spirvTest = src + "hop/native/test-spirv.py";
const sceneFragment = src + "hop/native/fixture/scene/shade.wgsl";
const vulkanInclude = "@linux/shader.inc";
const nativeBuild = src + "hop/native/build-target.py";
const nativeBuildTest = src + "hop/native/test-build-target.py";
const releaseScript = "package/scripts/package-release.js";
const releaseWorkflow = ".github/workflows/release.yml";
const wrapperManifest = "package/scripts/native-wrapper-build.mjs";
const wrapperFlags = src + "shared/native-compile-flags.ts";
const cubeRunner = "package/scripts/test-wgpu-cube.mjs";
const textBitmap = src + "sdks/main/__tests__/native-text-bitmap.test.ts";
const macTextTest = native + "macos/ui_text_test.cpp";
const macWrapperScript = src + "hop/native/wrapper.sh";
const linuxSymbols = "package/scripts/linux-release-symbols.mjs";
const linuxSymbolTest = "package/scripts/linux-release-symbols.test.mjs";
// Staging rewrites selected binaries in dist before the ABI checks run.
// Other binaries in the same tarball are not inputs to these two helpers.
const linuxWrapperInputs = [native + "linux/nativeWrapper.cpp", native + "linux/global_shortcuts.cpp",
	native + "linux/wayland_screen_capture.cpp", native + "linux/wayland_pipewire_capture.cpp",
	src + "shared/linux-wrapper-build.ts"];
const symbolStages = [
	{
		module: linuxSymbols,
		binaries: [...linuxWrapperInputs,
			src + "extractor/build.zig", src + "extractor/main.zig", src + "extractor/headless_installer.zig"],
		checks: ["package/scripts/verify-linux-elf-abi.test.ts"],
	},
	{
		module: "package/scripts/macos-release-symbols.mjs",
		binaries: [native + "macos/nativeWrapper.mm", src + "core/build.zig", src + "core/main.zig",
			nativeBuild, src + "hop/native/build.zig", src + "hop/native/main.zig", "package/scripts/macos-release.js"],
		checks: ["package/scripts/verify-macho-deployment-target.test.ts", "package/scripts/verify-macho-code-signing.test.ts"],
	},
];
const nativeBuildInputs = new Set(["hop/native/build.zig.zon", "hop/native/zwasm-hop-jit.patch",
	"hop/probe/windows-arm64.patch"].map(name => src + name));
const windowsLauncher = src + "launcher/windows_process_identity.integration.test.mjs";
const updaterBindings = "package/scripts/test-updater-bindings.mjs";
const wgpuTemplates = "package/scripts/test-wgpu-templates.mjs";
const wgpuTemplateTest = "package/scripts/test-wgpu-templates.test.mjs";
const odinTemplates = "package/scripts/test-odin-templates.mjs";
// These inputs are copied into scratch projects. In particular, a main.zig
// in an unrelated template must not select the native SDK tests.
const wgpuInputs = [
	...["go.mod", "src/go/main.go", "src/go/renderer_test.go", "src/go/internal/wgpuprobe/probe.go"]
		.map(name => "templates/go-maze-wgpu/" + name),
	...["Cargo.toml", "Cargo.lock", "build.rs", "src/main.rs"].map(name => "templates/rust-flock-wgpu/" + name),
	"templates/zig-wgpu/src/zig/main.zig",
	src + "sdks/go/go.mod", src + "sdks/rust/Cargo.toml", src + "sdks/rust/electrobun.rs",
	src + "sdks/zig/electrobun.zig", resourceRoutes,
];
const updaterLifecycle = "package/scripts/test-updater-lifecycle.mjs";
const updaterFixture = "package/scripts/updater-lifecycle-fixture.test.mjs";
const updaterApp = "package/test-apps/updater-lifecycle/";
const updaterConfig = updaterApp + "electrobun.config.ts";
const blockerHelper = "package/scripts/updater-lifecycle-windows-blocker.mjs";
const blockerScript = "package/scripts/updater-lifecycle-windows-blocker.ps1";
const blockerTest = "package/scripts/updater-lifecycle-windows-blocker.test.mjs";
const sdkArchitecture = "package/scripts/test-native-sdk-architecture.mjs";
const sdkArchitectureTest = "package/scripts/test-native-sdk-architecture.test.mjs";
const syncRunner = "package/scripts/core-synchronization-stress.mjs";
const syncBuilder = "package/scripts/build-windows-core-fixtures.mjs";
const syncComparison = "package/scripts/compare-windows-core-fixtures.mjs";
const syncContracts = ["package/scripts/core-architecture-coverage.test.mjs", "package/scripts/windows-core-fixtures.test.mjs"];
const windowsContracts = new Set(["windows-release-validation", "windows-signing-batches", "windows-zig-projects", "webview2-runtime",
	"windows-msvc-environment", "updater-lifecycle-target"].map(name => "package/scripts/" + name + ".test.mjs"));
const sparkSockets = src + "hop/native/test-sockets.mjs";
const linuxSpark = src + "hop/native/test-linux.sh";
const aotTest = src + "hop/native/aot/compile.test.mjs";
const aotBridge = src + "hop/native/aot/test-bridge.mjs";
const rayBatchTest = src + "hop/native/ray/test_batch.cpp";
const linuxApplications = src + "hop/native/test-applications.sh";
const linuxRpc = src + "hop/native/test-rpc.mjs";
const sparkHostWorkflow = ".github/workflows/spark-host.yml";
const packagedWorkflow = ".github/workflows/packaged-sidecars.yml";
const packagedDirectory = "package/scripts/packaged-sidecars/";
const packagedParents = packagedDirectory + "parents.mjs";
const packagedHelpers = packagedDirectory + "helpers.mjs";
const packagedSidecars = new Map([[packagedParents, "packaged-parents"], [packagedHelpers, "packaged-helpers"]]);
const bunAot = "package/scripts/test-bun-aot.mjs";
const webkitPartitions = "package/scripts/test-linux-webkit-partitions.mjs";
const webkitLifecycle = "package/scripts/test-webkit-lifecycle.mjs";
const webkitFocus = native + "linux/tests/run_webkit_focus.sh";
const webkitOutput = native + "linux/tests/run_webkit_output.sh";
const webkitDownloadTest = native + "linux/tests/webkit_download_session_test.cpp";
const uiWorkflow = ".github/workflows/ui-core.yml";
const uiData = src + "ui-core/testdata/";
const uiDataModule = uiData + "testdata.zig";
const gpuUi = src + "browser/gpu-ui/";
const gpuUiTest = file => file.startsWith(gpuUi) && /^[^/]+\.test\.mjs$/.test(file.slice(gpuUi.length));
const uiComponents = gpuUi + "components/";
const uiPanels = uiComponents + "panels.test.mjs";
const browserHop = src + "browser/hop/";
const browserBuild = browserHop + "build.mjs";
const browserPackages = [browserHop + "package.json", browserHop + "package-lock.json"];
const portableCef = src + "shared/cef-find-session.test.ts";
const cefFlags = "package/scripts/test-cef-remote-debugging.ts";
const assetBenchmark = native + "shared/asset_read_bench.cpp";
const linuxAutomation = src + "shared/linux-webkit-automation.test.ts";
const viewAssetTest = native + "linux/tests/view_asset_test.cpp";
const browserProbes = new Set(["accessibility", "accessibility-stream", "window"]
	.map(name => browserHop + "test-" + name + ".mjs"));
const browserFonts = [uiData + "fonts/Roboto-Subset.ttf", uiData + "fonts/LICENSE-Roboto.txt",
	uiComponents + "JetBrainsMono-Regular.ttf", uiComponents + "LICENSE-JetBrainsMono.txt"];
const sparkTemplates = "templates/test-hop.mjs";
const componentCss = src + "ui-core/src/components/electrobun.css";
const studioCss = "templates/spark-ui-kitchen-sink/style.css";
const studioStyles = "templates/studio-styles.mjs";
const componentStudio = "kitchen/scripts/component-studio.mjs";
const sparkTemplateSources = ["main.ts", "cube.ts", "artwork.ts", "shaders.ts", "electrobun.config.ts"];
const sparkFuel = "scripts/spark-template-fuel/test.mjs";
const cursorBunny = "templates/test-cursor-bunny.mjs";
// These tests pass in-memory projects to the compiler. Remix checks compile
// a second version of the same files. A shared basename is not a dependency.
const sceneTemplates = new Map([
	["templates/test-hop-3d.mjs", ["wgpu-babylon", "wgpu-threejs"]],
	["templates/test-tab-browser.mjs", ["multitab-browser"]],
	["templates/test-radiance.mjs", ["light-garden"]],
	...["drift-belt", "moonfall", "rally-club", "prism-break", "light-garden", "cursor-bunny"]
		.map(name => ["templates/test-" + name + ".mjs", [name]]),
]);
const kitchenCompile = "kitchen/src/spark/compile.mjs";
const observationTasks = new Map();
// These names are either generated inside a scratch project or covered
// by the exact fixture paths below. Skip broad basename matching for them.
const skipBasenames = new Map([
	...[wgpuTemplates, wgpuTemplateTest].map(runner => [runner, wgpuInputs.map(file => path.basename(file))]),
	[linuxAutomation, ["main.zig", "automation.zig", "nativeWrapper.cpp", "view_asset_test.cpp"]],
	[linuxRpc, ["rpc.js"]],
	[aotTest, ["compile.mjs"]],
	[aotBridge, ["compile.mjs", "bridge-test.zig"]],
	[browserHop + "test-window.mjs", ["surface.js"]],
	...["cursor", "fonts", "system-glyphs"].map(name => [gpuUi + name + ".test.mjs", ["surface.js"]]),
	[browserHop + "test-accessibility.mjs", ["runtime.js"]],
	[browserHop + "test-accessibility-stream.mjs", ["accessibility.js"]],
	["package/scripts/validate-native-devkit.test.mjs", ["build.ts", "cottontail-version.ts",
		"verify-macho-deployment-target.js", "verify-macho-code-signing.js", "verify-linux-elf-abi.js"]],
	[sparkTemplates, [...sparkTemplateSources, "view.html", "index.ts", "thunder.ts", "thumper.ts"]],
	...Array.from(sceneTemplates.keys(), runner => [runner, ["main.ts", "artwork.ts", "index.ts",
		"thunder.ts", "thumper.ts", "compiler.js", "guest.js"]]),
	[sparkFuel, ["build.zig", "meter.zig", "thunder.zig", "compiler.js"]],
	[macSparkUpdates, ["driver.zig", "electrobun.zig", "hop-compiler.mjs", "main.ts", "main.zig", "managed_updates.zig",
		"options.zig", "root.zig", "rpc.js", "thunder.mm", "thunder.zig", "ui.wgsl"]],
	["package/scripts/perf/bindings/bench.test.mjs", ["bench.zig", "bench.mjs"]],
	["package/scripts/perf/rpc/bench.test.mjs", ["bench.mjs"]],
	[sparkSidecars, ["main.ts", "echo.ts", "linger.ts", "index.ts", "index.js", "sidecar-rpc.app.ts",
		"sidecar-rpc-echo.zig", "sidecar_rpc.zig", "electrobun.config.ts", "hutch.config.ts"]],
	[sparkSidecarContract, ["index.js"]],
	["package/scripts/perf/windows/zig-build.test.mjs", ["build.ts"]],
	[sparkKitchen, ["main.ts", "artwork.ts", "compile.mjs"]],
	[sparkCompact, ["main.ts", "compile.mjs", "main.wasm", "view.html"]],
	[stageSdkTest, ["main.zig", "build.zig", "guest.zig", "component_vm_test.zig"]],
	[shaderTest, ["main.zig", "build.zig", "root.zig"]],
	["package/scripts/stage-spark-sdk.test.mjs", ["main.ts"]],
	["package/scripts/spark-bundle.test.mjs", ["compile.mjs"]],
]);
// The SDKs load optional Core exports by name. Record feature consumers
// explicitly so a shared ABI change also reaches tests outside Zig.
const desktopHeaders = new Set([
	"file_drag", "native_file_drag", "webview_lifecycle", "webkit_lifecycle", "webview2_navigation",
	"save_as", "login_item", "webview_policy", "webview_creation", "webkit_navigation_guard", "cef_capture_consent",
	"clipboard", "clipboard_formats", "secret", "secret_service", "windows_secret", "system_appearance",
	"appearance_observer", "webkit_session_network", "webview2_session_network", "power", "tray", "tray_menu", "native_image", "image_codec", "tray_image",
]);
function desktopBridge(file) {
	if (!file.startsWith(native) || cefDecoderHeaders.has(file)) return false;
	const name = path.basename(file).split(".")[0];
	return desktopHeaders.has(name) || /^(?:webview2?|webkit|cef|session)_(?:downloads?|output|resources|network)(?:_|$)/.test(name);
}
const linuxHarness = /^package\/src\/native\/linux\/tests\/run_(?:webkit_output|native_file_drag|system_appearance|power|ui_frame|x11_event_source|cef_parent_lifetime|tray_menu|image_codec|clipboard_formats|webkit_overlay|webkit_focus)\.sh$/;
const linuxFrame = native + "linux/tests/run_ui_frame.sh";
const linuxX11Source = native + "linux/tests/run_x11_event_source.sh";
const linuxResize = "package/scripts/test-linux-window-resize-native.js";
const linuxCefParent = native + "linux/tests/run_cef_parent_lifetime.sh";
const cefTests = native + "linux/tests/";
const cefIsolated = cefTests + "verify_cef_isolated.sh";
const cefBuild = cefTests + "build_cef_output.sh";
const cefResources = cefTests + "run_cef_resources.sh";
const retentionTest = cefTests + "test_cef_output_retention.py";
const retentionProbe = cefTests + "cef_output_retention.py";
const cefDecoders = ["cef_viewport_png", "cef_output_bytes"].map(name => native + "shared/" + name);
const cefDecoderHeaders = new Set(cefDecoders.map(file => file + ".h"));
const cefProbes = new Set([...cefDecoders.map(file => file + "_test.cpp"), cefTests + "cef_output_test.cpp",
	cefTests + "cef_output_wrapper_test.cpp", cefTests + "cef_resources_test.cpp"]);
const cefFixtures = new Set([...cefProbes, native + "shared/cef_output_pdf_fixture.h",
	cefTests + "cef_output_fixture.h", cefBuild, cefIsolated, cefResources, retentionProbe, retentionTest,
	cefTests + "run_cef_output.sh", cefTests + "cef_runtime.Dockerfile"]);
const linuxCefLifecycle = "package/scripts/test-linux-cef-lifecycle.mjs";
const linuxCefUnit = "package/scripts/test-linux-cef-lifecycle.test.mjs";
const linuxKitchenCef = "kitchen/src/tests/macos-cef.test.ts";
const vmRunner = "package/scripts/test-vm.ts";
const checkRelease = "package/scripts/check-release.ts";
const publicationContract = "package/scripts/release-publication-contract.test.mjs";
const workflowEntry = /^\.github\/workflows\/[^/]*\.yml$/;
const coreHostTransport = "package/scripts/core-host-transport.test.mjs";
const macFocus = "package/scripts/test-macos-webview-focus.mjs";
const macLaunch = "package/scripts/test-macos-launch-events.sh";
const macResources = "package/scripts/test-macos-webview-resources.sh";
const winDll = native + "win/nativeWrapper.cpp";
const winDllTasks = new Map(["sessions", "webview-focus", "menus", "cef-lifecycle", "browser-behavior"]
	.map(name => ["package/scripts/test-windows-" + name + ".mjs", "test:windows-" + name]));
const winCef = "package/scripts/test-windows-cef-lifecycle.mjs";
const sceneIdle = src + "hop/native/fixture/scene/check.sh";
const desktopShell = "scripts/ci-desktop-shell.mjs";
const desktopSetup = "scripts/prepare-windows-desktop.ps1";
const desktopWorkflows = new Map([
	[releaseWorkflow, "architecture-checks"],
	[".github/workflows/test-vm.yml", "test:vm"],
	[".github/workflows/desktop-smoke.yml", "desktop-smoke"],
	[".github/workflows/source-desktop-smoke.yml", "source-desktop-smoke"],
]);
const smokeDriver = "scripts/desktop-smoke/desktop.py";
const launcherWorkflow = ".github/workflows/launcher-stdio.yml";
const cefAction = ".github/actions/cef-wrapper/action.yml";
const cefKey = ".github/actions/cef-wrapper/key.mjs";
const cefWarmer = ".github/workflows/cef-cache.yml";
const cefCacheTest = ".github/actions/cef-wrapper/cache.test.mjs";
const nativeReleaseProbes = new Set([bunAot, sparkCompact, macLaunch, macResources, cefIsolated, cefFlags, cubeRunner, sceneIdle, spirvTest, shaderTest, linuxResize,
	macSparkUpdates, linuxSpark, metalPresenters, sparkFuel, sparkTemplates, ...sceneTemplates.keys(), ...winDllTasks.keys()]);
const winUi = "package/scripts/test-windows-ui-native.js";
const winWrapperTest = "package/scripts/windows-ui-wrapper.test.mjs";
const verifyDevkit = "package/scripts/verify-spark-devkit.mjs";
const uiHost = src + "ui-core/src/host/electrobun.zig";
const macRunner = "package/scripts/test-macos-native.mjs";
const winRunner = "package/scripts/test-windows-native-harness.mjs";
const sparkRunner = src + "browser/hop/test-bindings.mjs";
const sparkComponentTests = src + "browser/hop/test-component-sdk.mjs";
const perf = "package/scripts/perf/";
const perfWorkflow = ".github/workflows/performance.yml";
const asarBench = perf + "windows/asar.py";
const asarFixture = native + "shared/windows_asar_test.cpp";
const namespaceAction = ".github/actions/namespace-build-cache/action.yml";
const managedDir = ".github/actions/managed-compiler/";
const managedAction = managedDir + "action.yml";
const managedLock = managedDir + ".hutch/dependencies.lock";
const desktopPython = ".github/actions/windows-arm-desktop-python/";
const desktopPythonAction = desktopPython + "action.yml";
const desktopPythonTest = desktopPython + "cache.test.mjs";
const warmWorkflow = ".github/workflows/zig-cache.yml";
const perfRunner = perf + "run.mjs";
const appBench = perf + "app/";
const studio = appBench + "studio.py";
const webviewWorkflow = ".github/workflows/webview-performance.yml";
const webviewBench = perf + "webview/";
const webviewDriver = webviewBench + "paired.py";
const webviewContract = webviewBench + "test_paired.py";
const webviewFixture = webviewBench + "fixture/";
const webviewModules = new Map([
	["paired", webviewDriver], ["bundles", webviewBench + "bundles.py"], ["tree", webviewBench + "tree.py"],
	["linux", appBench + "linux.py"], ["studio", studio], ["metal", appBench + "metal.py"],
]);
const webviewCode = new Set(webviewModules.values());
const rpcBench = perf + "rpc/bench.mjs";
const bindingBench = perf + "bindings/bench.mjs";
const bindingSource = perf + "bindings/bench.zig";
const sceneBench = perf + "scene/bench.mjs";
const sceneSource = perf + "scene/scene.cpp";
const zigBench = perf + "windows/zig_build.py";
const zigBenchTests = [perf + "windows/test_zig_build.py", perf + "windows/zig-build.test.mjs"];
// Keep each native driver and shipping presenter scoped to its real hosts.
// A revision before the desktop port can only measure Studio on macOS.
const studioPlatforms = new Map([
	[appBench + "input/driver.m", ["macos"]], [appBench + "linux.py", ["linux"]], [appBench + "windows.py", ["win"]],
	[native + "macos/nativeWrapper.mm", ["macos"]], [native + "linux/nativeWrapper.cpp", ["linux"]],
	[native + "win/nativeWrapper.cpp", ["win"]],
	[src + "hop/native/component_linux.cpp", ["linux"]], [src + "hop/native/component_windows.cpp", ["win"]],
	[src + "hop/native/presenter.mm", ["macos"]], [src + "hop/native/platform.cpp", ["linux", "win"]],
	[src + "hop/native/thunder.mm", ["macos"]],
]);
// Core stem, trusted JS binding, optional Go/Odin naming exceptions and
// Spark host/guest pair. Missing Spark entries keep host-only APIs private.
const desktopFeatures = {
	webview_lifecycle: { js: "webviewLifecycle", spark: ["view_lifecycle", "view-lifecycle"] },
	file_drag: { js: "fileDrag", odin: "drag_files" },
	webview_policy: { js: "webviewPolicy" },
	webview_downloads: { js: "webviewDownloads", odin: "webview_download" },
	webview_output: { js: "webviewOutput", spark: ["view_output", "view-output"] },
	webview_resources: { js: "webviewResources" },
	session_network: { js: "sessionNetwork" },
	system_appearance: { js: "systemAppearance", spark: ["appearance", "appearance"] },
	clipboard: { js: "clipboard", spark: ["clipboard", "clipboard"] },
	secrets: { js: "secrets", go: "secret", odin: "secret" },
	power: { js: "power", spark: ["power", "power"] },
	tray: { js: "trayControls", spark: ["trays", "tray-control"] },
	native_image: { js: "NativeImage", odin: "image", spark: ["images", "images"] },
};
const coreFeatures = new Set([src + "core/system_observer.zig"]);
const bindings = new Set([src + "sdks/main/proc/systemObserver.ts"]);
const featureEdges = [];
// Synthetic projects compile the SDK sources through Hutch. They have no
// package.json import graph pointing back at the runtime or staged devkit.
for (const runner of packagedSidecars.keys()) {
	for (const input of ["package/hutch.config.ts", packageManifest, "package/build.ts",
		".github/actions/install-hutch/action.yml", "scripts/ci-desktop-shell.mjs", sdkArchitecture,
		...["launcher/main.zig", "core/sidecar_abi.zig", "core/sidecar_fixture.zig",
			"sdks/main/core/Sidecar.ts", "sdks/hop/starter/icon.png", "sdks/hop/starter/icon.ico",
			"shared/cottontail-version.ts", "shared/build-dependencies.ts"].map(p => src + p), sparkSidecars]) {
		featureEdges.push([input, runner]);
	}
}
// The relocated Bun application embeds the JS launcher and an electrobun/main
// worker. Its generated project has no tracked imports of those entry points.
for (const input of ["package/hutch.config.ts", packageManifest, ".github/actions/install-hutch/action.yml",
	...["launcher/build.zig", "launcher/main.zig", "launcher/main.ts", "core/main.zig", "sdks/main/index.ts",
		"shared/native-devkit-manifest.ts", "sdks/hop/starter/icon.png", "sdks/hop/starter/icon.ico"].map(p => src + p)]) {
	featureEdges.push([input, bunAot]);
}
for (const input of ["guest.ts", "main.go", "main.rs", "main.zig"]) featureEdges.push([packagedDirectory + input, packagedParents]);
for (const input of ["sdks/main/__tests__/sidecar.app.ts", "sdks/odin/sidecar_smoke/main.odin", "sdks/odin/electrobun.odin",
	"sdks/rust/electrobun.rs", "sdks/zig/electrobun.zig", "sdks/hop/index.ts", "hop/native/sidecars.zig"]) {
	featureEdges.push([src + input, packagedParents]);
}
featureEdges.push(["templates/rust-flock-wgpu/Cargo.lock", packagedParents],
	["package/test-apps/updater-lifecycle-native/build.zig", packagedParents],
	[packagedDirectory + "host.ts", packagedHelpers],
	[src + "hop/native/fixture/sidecar/echo.ts", packagedHelpers],
	[src + "hop/native/worker.zig", packagedHelpers]);
// Both VM lanes build Kitchen from source. The architecture harness invokes
// Hutch with a variant environment, so its imports don't identify the mains.
for (const input of ["kitchen/electrobun.config.ts", "kitchen/build.zig", "kitchen/Cargo.toml", "kitchen/Cargo.lock",
	"kitchen/go.mod", "kitchen/src/zig/main.zig", "kitchen/src/odin/main.odin", "kitchen/src/go/main.go",
	"kitchen/src/rust/main.rs"]) {
	featureEdges.push([input, vmRunner], [input, sdkArchitecture]);
}
// Published-kit measurements consume staged binaries from the selected
// release. A runtime change recommends measuring a kit built from that change.
featureEdges.push(
	// The Windows comparison launches the package build with a temporary
	// install prefix. Each project still uses its actual release inputs.
	["package/build.ts", zigBench],
	[zigBench, perf + "windows/test_zig_build.py"],
	["package/build.ts", perf + "windows/zig-build.test.mjs"],
	[".github/actions/vendor-compiler/action.yml", zigBench],
	[".github/actions/vendor-compiler/checksums.json", ".github/actions/vendor-compiler/archive.mjs"],
	[".github/actions/vendor-compiler/archive.mjs", zigBench],
	...["launcher/build.zig", "launcher/main.zig", "core/build.zig", "core/main.zig", "core/sidecar_abi.zig",
		"ui-core/build.zig", "ui-core/src/lib.zig", "extractor/build.zig", "extractor/main.zig",
		"extractor/headless_installer.zig", "extractor/windows_update_http.c", "extractor/windows_uninstall_prompt.c"]
		.map(name => [src + name, zigBench]),
	[appBench + "published.mjs", studio],
	[perfRunner, studio], [appBench + "metal.py", studio],
	[appBench + "windows_driver.cpp", appBench + "windows.py"],
	...[...studioPlatforms.keys()].map(input => [input, studio]),
	...[appBench + "input/", appBench + "editor/", "templates/spark-ui-kitchen-sink/"]
		.flatMap(dir => ["main.ts", "style.css", "view.html"].map(name => [dir + name, studio])),
	...["core/main.zig", "launcher/main.zig", "browser/hop/compiler-cli.mjs", "hop/native/spark-bundle.mjs",
		"hop/native/main.zig", "hop/native/presenter.zig", "hop/native/component_device.zig",
		"hop/native/aot/compile.mjs", "hop/native/build-target.py"].map(name => [src + name, studio]),
	...["test_desktop.py", "test_studio.py"].map(name => [studio, appBench + name]),
	[appBench + "editor/check.mjs", appBench + "test_studio.py"],
	[appBench + "linux.py", appBench + "test_linux.py"],
	[appBench + "metal.py", appBench + "test_metal.py"],
	[appBench + "windows.py", appBench + "windows_test.py"],
	// The native RPC harness instruments views.zig, appends the bridge and
	// links the result with a CoreFoundation driver outside Zig's import graph.
	...[src + "hop/native/views.zig", perf + "rpc/benchmark.c", perf + "rpc/bridge.zig.part"]
		.map(name => [name, rpcBench]),
	// The standalone ten-call Studio fixture receives its two Zig modules
	// from the Node compiler command. It has no release workflow step.
	[src + "hop/native/guest_string.zig", bindingSource],
	[src + "ui-core/src/reactive.zig", bindingSource],
	[bindingSource, bindingBench], [perfRunner, bindingBench],
	// The scene diagnostic substitutes the mapped buffer and final sink.
	// Request it for changes to the real caller as well as the compiled fixture.
	...[perfRunner, sceneSource, ".github/actions/spark-scene/action.yml", sparkHostWorkflow,
		src + "hop/native/platform.cpp", src + "hop/native/presenter.zig", src + "hop/native/component_device.zig"]
		.map(name => [name, sceneBench]),
);
// The standalone Kitchen tests construct source paths at runtime. Their
// compiler, scratch project and input files differ from the application build.
for (const [language, ext, fullscreen] of [
	["zig", "zig", "fullscreen_observation"], ["rust", "rs", "fullscreen_observation"],
	["go", "go", "fullscreen_restoration"],
]) {
	const task = language + "-webview-observations";
	const runner = "kitchen/scripts/test-" + task + ".mjs";
	observationTasks.set(runner, "test:" + task);
	for (const module of ["webview_observations", "window_size_observation", fullscreen]) {
		const stem = "kitchen/src/" + language + "/" + module;
		featureEdges.push([stem + "." + ext, runner]);
		if (language === "go") featureEdges.push([stem + "_test.go", runner]);
	}
	if (language === "rust") featureEdges.push(["kitchen/Cargo.lock", runner]);
	if (language !== "zig") featureEdges.push([src + "shared/" + language + "-version.ts", runner]);
}
// The deployment tests launch helpers and stage outputs that have no
// import edge. Only connect them in revisions containing the actual runner.
featureEdges.push(
	...wgpuInputs.map(input => [input, wgpuTemplates]),
	[src + "sdks/odin/electrobun.odin", odinTemplates],
	["package/scripts/odin-template-sdk.test.mjs", odinTemplates],
	// The producer imports the native harness's flags and links the same
	// Core and adapter sources. Native execution stays on Windows ARM.
	[src + "core/main.zig", syncRunner],
	["package/scripts/core-synchronization-stress.zig", syncRunner],
	...["windows-core-sync", "windows-native-harness", "release"].map(name =>
		[".github/workflows/" + name + ".yml", syncBuilder]),
	[".github/workflows/windows-native-harness.yml", winRunner],
	[syncBuilder, syncComparison],
	[src + "core/sidecar_owner.c", src + "core/sidecar_abi.zig"],
	[releaseWorkflow, ownerProbe],
	[releaseWorkflow, src + "shared/linux-abi-release-contract.test.ts"],
	["package/build.ts", ownerProbe],
	// These AssemblyScript tests are supplied to the Wasm compiler as
	// virtual project files, so there is no Node import to follow.
	...["async", "json", "reactive", "reconcile"].map(name =>
		[src + "sdks/hop/" + name + ".test.ts", sparkComponentTests]),
	// Scene wait/resume opcodes cross the guest and host without an import.
	[src + "sdks/hop/index.ts", sparkRunner],
	[src + "hop/native/child_ui.zig", sparkRunner],
	...["index.ts", "thunder.ts", "thumper.ts"].map(name => [src + "sdks/hop/" + name, sparkTemplates]),
	[browserBuild, cursorBunny],
	// The native fuel meter copies its project and Thunder validator and
	// links the zwasm checkout prepared by build-target.py.
	...[nativeBuild, src + "hop/native/build.zig.zon", src + "sdks/zig/thunder.zig",
		"scripts/spark-template-fuel/build.zig", "scripts/spark-template-fuel/meter.zig"]
		.map(input => [input, sparkFuel]),
	// The loopback test combines a staged launcher, wrapper, Core and
	// compiler with a scratch helper, instrumented AOT host and guest.
	...["launcher/main.zig", "core/main.zig", "core/updater.zig", "native/macos/nativeWrapper.mm",
		"core/updater_transport.zig", "extractor/prepare_update_http.zig",
		"extractor/main.zig", "extractor/macos_uninstall_prompt.m", "extractor/update_snapshot_space.c",
		"hop/native/main.zig", "hop/native/managed_updates.zig", "hop/native/thunder.mm", "hop/native/rpc.js",
		"hop/native/aot/compile.mjs", "hop/native/aot/gen-bridge.mjs", "hop/native/aot/bridge.c",
		"browser/hop/build-compiler.mjs", "browser/hop/compiler-cli.mjs", "browser/hop/compiler.js",
		"sdks/zig/electrobun.zig", "sdks/zig/thunder.zig", "ui-core/src/root.zig"]
		.map(input => [src + input, macSparkUpdates]),
	...[nativeBuild, stageShaders, "package/scripts/spark-updates-test.zig", "package/scripts/spark-updates-test.mm"]
		.map(input => [input, macSparkUpdates]),
	...["launcher/main.zig", "launcher/build.zig", "core/build.zig", "core/sidecar_abi.zig",
		"core/sidecar_owner_fixture.c", "core/sidecar_owner_transport_test.c", "core/sidecar_owner.c",
		"core/sidecar_spawn.c"].map(name => [src + name, ownerProbe]),
	...["launcher/main.zig", "core/main.zig"].flatMap(name =>
		[[src + name, desktopRelaunch], [src + name, sparkRelaunch]]),
	["package/scripts/fixtures/desktop-relaunch.zig", desktopRelaunch],
	...["hop/native/main.zig", "hop/native/fixture/relaunch/main.ts", "browser/hop/compiler-cli.mjs",
		"sdks/hop/lifecycle.ts", "sdks/hop/index.ts"].map(name => [src + name, sparkRelaunch]),
	[src + "launcher/main.zig", windowsLauncher],
	[src + "extractor/headless_installer.zig", deltaTest],
	[src + "hop/native/ray/compile.py", sparkRays],
	[src + "hop/native/ray/query.wgsl", sparkRays],
	["kitchen/src/spark/ray-check.ts", sparkRays],
	[kitchenCompile, sparkKitchen],
	...["main.ts", "scene.ts", "checks.ts", "settings.ts", "icon.png", "icon.ico", "view.html",
		"style.css", "assets/sentinel.txt", "pages/about.html"].map(name => ["kitchen/src/spark/" + name, kitchenCompile]),
	...["session", "window", "multi-ui", "scenes", "rpc", "tray", "tabs", "web-chrome"]
		.map(name => ["kitchen/src/spark/" + name + "-check.ts", sparkKitchen]),
	["kitchen/src/spark/pages/chrome.html", sparkKitchen],
	["kitchen/src/spark/pages/rpc.html", sparkKitchen],
	...["main.ts", "artwork.ts", "style.css", "view.html"].map(name => ["templates/spark-multitab-browser/" + name, sparkKitchen]),
	[src + "hop/native/sockets.zig", sparkSockets],
	[sparkSockets, linuxSpark],
	[src + "hop/native/component_device_test.zig", linuxSpark],
	[src + "native/macos/spark_mask_hit_test.mm", sparkKitchen],
	// The desktop UI host resolves its optional frame timer dynamically.
	// The release kit checks each wrapper's exports even without a display.
	...["linux/nativeWrapper.cpp", "win/nativeWrapper.cpp", "macos/nativeWrapper.mm"]
		.flatMap(name => [[uiHost, native + name], [native + name, verifyDevkit]]),
	[verifyDevkit, "package/scripts/verify-spark-devkit.test.mjs"],
	[native + "macos/webview_focus.test.mm", macFocus],
	[native + "macos/nativeWrapper.mm", macFocus],
	// Only the standalone translation unit resolves this include through
	// test_stubs. The production wrapper uses the vendor header.
	[native + "shared/test_stubs/include/cef_command_line.h", native + "shared/chromium_flags.test.cpp"],
	["package/hutch.config.ts", cefFlags],
	[src + "shared/build-dependencies.ts", cefFlags],
	// The subprocess executable and vendor libraries are copied or linked
	// into a temporary app. Neither fixture imports the helper's source.
	// LaunchServices opens the staged launcher, Core and wrapper as a bundle.
	...[native + "macos/launch_events.test.mm", native + "macos/nativeWrapper.mm",
		src + "launcher/main.zig", src + "core/main.zig", src + "core/launch.zig",
		"package/scripts/macos-release.js", wrapperManifest, wrapperFlags].map(input => [input, macLaunch]),
	[native + "macos/cef_process_helper_mac.cc", macResources],
	["package/scripts/macos-release.js", macResources],
	[native + "win/cef_process_helper_win.cpp", winCef],
	...[native + "shared/wgpu_cube.cpp", native + "shared/wgpu_cube_test.cpp", src + "shared/build-dependencies.ts",
		native + "shared/wgpu_request.cpp", native + "shared/wgpu_request_test.cpp",
		native + "shared/wgpu_readback.cpp", native + "shared/wgpu_readback_test.cpp",
		native + "shared/wgpu_status.cpp", native + "shared/wgpu_status_test.cpp",
		native + "shared/wgpu_status_ffi.cpp", src + "sdks/main/__tests__/webgpuStatus.ffi.ts",
		"package/hutch.config.ts"].map(input => [input, cubeRunner]),
	...[native + "macos/ui_text.cpp", "package/build.ts", wrapperManifest, wrapperFlags].map(input => [input, macTextTest]),
	// The isolated verifier links both vendor CEF and the staged wrapper.
	// It does not run the Kitchen app or depend on its VM launcher.
	...[cefBuild, cefTests + "run_cef_output.sh", cefTests + "cef_runtime.Dockerfile",
		...linuxWrapperInputs, native + "linux/cef_loader.cpp", native + "linux/cef_process_helper_linux.cpp",
		"package/scripts/verify-linux-elf-abi.js", src + "shared/build-dependencies.ts"]
		.map(input => [input, cefIsolated]),
	...[macResources, winCef, linuxCefLifecycle, cefIsolated, linuxCefParent].map(runner => [src + "shared/cef-version.ts", runner]),
	...[linuxKitchenCef, native + "linux/nativeWrapper.cpp", native + "linux/cef_process_helper_linux.cpp",
		"kitchen/scripts/kitchen-matrix.ts", src + "launcher/main.zig", src + "core/main.zig",
		src + "sdks/main/core/BrowserView.ts", src + "sdks/main/core/BrowserWindow.ts"]
		.map(input => [input, linuxCefLifecycle]),
	...[macResources, ...winDllTasks.keys()].map(runner => [src + "shared/build-dependencies.ts", runner]),
	[native + "shared/windows_ui_frame_schedule_test.cpp", winUi],
	[winDll, winUi],
	[src + "ui-core/src/render/wgpu.zig", metalPresenters],
	[src + "sdks/hop/starter/icon.png", sparkSidecars],
	...[...nativeBuildInputs, src + "hop/native/build.zig", src + "hop/native/rpc.js",
		src + "sdks/zig/thunder.zig"].map(name => [name, nativeBuild]),
	[nativeBuild, nativeBuildTest],
	[nativeBuild, stageSdkTest],
	[browserBuild, "package/scripts/stage-spark-sdk.test.mjs"],
	...browserFonts.map(asset => [asset, browserBuild]),
	...["html", "css", "json"].map(ext => [uiData + "components/panels." + ext, uiPanels]),
	[uiData + "fonts/Roboto-Subset.ttf", uiPanels],
	// The release smoke test builds both guest modes through the staged devkit.
	...[nativeBuild, ...["launcher/main.zig", "hop/native/fixture/compact/main.ts", "hop/native/spark-treeshake.mjs", "hop/native/spark-bundle.mjs",
		"hop/native/aot/compile.mjs", "hop/native/aot/gen-bridge.mjs", "hop/native/aot/bridge.c",
		"browser/hop/build-compiler.mjs", "browser/hop/compiler-cli.mjs",
		"sdks/hop/index.ts", "sdks/hop/thunder.ts"].map(file => src + file)]
		.map(input => [input, sparkCompact]),
	...["aot/compile.mjs", "aot/gen-bridge.mjs", "aot/bridge.c", "spark-bundle.mjs", "spark-treeshake.mjs"]
		.map(name => [src + "hop/native/" + name, "package/scripts/verify-spark-devkit.test.mjs"]),
	[stageShaders, metalPresenters],
	[stageShaders, nativePresenters],
	...["expose.c", "main.ts", "style.css", "view.html"].map(name => [exposureDir + name, x11Exposure]),
	...["hop/native/component_linux.cpp", "hop/native/component_device.zig", "hop/native/presenter.zig",
		"hop/native/platform.cpp", "native/linux/nativeWrapper.cpp", "browser/hop/compiler-cli.mjs"]
		.map(name => [src + name, x11Exposure]),
	[nativeBuild, x11Exposure],
	[stageShaders, x11Exposure],
	// Release builds run one compiled scene as Wasm and as an AOT guest.
	// Both launch through a staged kit rather than importing these sources.
	...["hop/native/fixture/scene/drive.sh", "hop/native/fixture/scene/main.ts",
		"hop/native/main.zig", "hop/native/platform.cpp", "hop/native/spark-bundle.mjs",
		"hop/native/aot/compile.mjs", "hop/native/aot/gen-bridge.mjs", "hop/native/aot/bridge.c",
		"launcher/main.zig", "native/linux/nativeWrapper.cpp", "browser/hop/build-compiler.mjs",
		"browser/hop/compiler-cli.mjs", "browser/hop/compiler.js", "sdks/hop/index.ts", "sdks/hop/thunder.ts"]
		.map(name => [src + name, sceneIdle]),
	[nativeBuild, sceneIdle],
	...Array.from(presenterPlatforms.keys(), name => [name, nativePresenters]),
	...["component_metal_test.mm", "component_bitmap_test.mm", "default_menu_macos_test.mm"]
		.map(name => [src + "hop/native/" + name, metalPresenters]),
	...["shader.py", "component_windows_shader.py", "component_linux_shader.py"].map(name => [src + "hop/native/" + name, stageShaders]),
);
for (const [name, { js, go = name, odin = name, spark }] of Object.entries(desktopFeatures)) {
	const core = src + "core/" + name + ".zig";
	const proc = src + "sdks/main/" + (js === "NativeImage" ? "core/" : "proc/") + js + ".ts";
	const goModule = src + "sdks/go/" + go + ".go";
	for (const consumer of [proc, goModule, src + "sdks/odin/" + odin + "_test.odin",
		src + "sdks/zig/electrobun.zig", src + "sdks/rust/electrobun.rs", src + "sdks/odin/electrobun.odin"]) {
		featureEdges.push([core, consumer]);
	}
	featureEdges.push([goModule, src + "sdks/go/" + go + "_test.go"]);
	coreFeatures.add(core);
	bindings.add(proc);
	if (!spark) continue;
	const host = src + "hop/native/" + spark[0] + ".zig";
	const probe = src + "browser/hop/test-" + spark[1] + ".mjs";
	bindings.add(host);
	featureEdges.push([core, host], [host, probe], [src + "sdks/hop/index.ts", probe], [host, linuxSpark]);
}
// Both tests consume the worker through a staged devkit. Keep these edges
// revision-specific so a newly introduced probe is attributed to its own tree.
for (const name of ["hop/native/fixture/sidecar/echo.ts", "hop/native/worker.zig", "hop/native/build-target.py",
	"browser/hop/build-compiler.mjs", "browser/hop/compiler-cli.mjs", "browser/hop/compiler.js"]) {
	featureEdges.push([src + name, sparkWorker], [src + name, sparkSidecars]);
}
for (const name of ["hop/native/fixture/sidecar/main.ts", "hop/native/fixture/sidecar/witness.c",
	"launcher/main.zig", "hop/native/main.zig",
	"hop/native/sidecars.zig", "hop/native/lifecycle.zig", "hop/native/images.zig", "sdks/hop/index.ts",
	"hop/native/aot/compile.mjs", "hop/native/aot/gen-bridge.mjs", "hop/native/aot/bridge.c"]) {
	featureEdges.push([src + name, sparkSidecars]);
}
// The native SDK tests read these vectors by sibling path. Only Zig uses
// an embed that is directly visible in the source dependency graph.
for (const fixture of ["go/webview_resources_test.go", "odin/webview_resources_test.odin",
	"rust/electrobun.rs", "main/proc/webviewResources.test.ts"]) {
	featureEdges.push([resourceRoutes, src + "sdks/" + fixture]);
}
const externalEdges = [
	// A separately compiled source has no #include back to its link consumers.
	...[native + "linux/nativeWrapper.cpp", winDll, native + "macos/nativeWrapper.mm",
		native + "shared/webview_html_test.cpp"]
		.map(consumer => [native + "shared/webview_html.cpp", consumer]),
	[native + "linux/nativeWrapper.cpp", linuxCefParent],
	[native + "shared/pending_resize_queue_test.cpp", linuxCefParent],
	[native + "shared/pending_resize_queue_test.cpp", winUi],
	[src + "core/webview_lifecycle.zig", src + "shared/webview-lifecycle-native.test.ts"],
	[src + "core/file_drag.zig", src + "sdks/hop/file-drag.ts"],
	[src + "core/file_drag.zig", src + "hop/native/file_drag.zig"],
	[src + "sdks/hop/file-drag.ts", src + "browser/hop/test-bindings.mjs"],
	[src + "sdks/hop/file-drag.ts", sparkSurface],
	[src + "hop/native/file_drag.zig", src + "browser/hop/test-bindings.mjs"],
	[src + "hop/native/file_drag.zig", linuxSpark],
	[src + "native/linux/tests/native_file_drag_test.cpp", src + "native/linux/tests/run_native_file_drag.sh"],
	[src + "preload/index.ts", preload],
	[src + "preload/index-sandboxed.ts", preload],
	[src + "preload/build.ts", preload],
	[src + "ui-core/src/render/ui.wgsl", stageShaders],
	[stageShaders, "@native-shaders"],
	["@native-shaders", src + "hop/native/main.zig"],
	[src + "ui-core/src/browser.zig", "@ui.wasm"],
	[src + "ui-core/build-browser.sh", "@ui.wasm"],
	["@ui.wasm", browserBuild],
	[browserBuild, "@mobile-browser-kit"],
	[src + "core/main.zig", "@Core-ABI"],
	["@Core-ABI", src + "shared/native-symbol-contract.test.ts"],
	[src + "core/updater_spawn.c", src + "core/main.zig"],
	[src + "core/sidecar_spawn.c", src + "core/sidecar_abi.zig"],
	[src + "core/sidecar_fixture.zig", src + "core/sidecar_abi.zig"],
	[src + "config/stage-sidecars.ts", "@Resources/sidecars/sidecars.json"],
	["@Resources/sidecars/sidecars.json", src + "core/sidecar_manifest.zig"],
	[src + "core/sidecar_abi.zig", src + "sdks/main/proc/sidecarNative.ts"],
	[src + "core/sidecar_abi.zig", src + "hop/native/sidecars.zig"],
	[src + "sdks/main/proc/sidecarNative.ts", src + "sdks/main/__tests__/sidecar-rpc.app.ts"],
	[src + "sdks/main/__tests__/sidecar-rpc-echo.zig", src + "sdks/main/__tests__/sidecar-rpc.app.ts"],
	...["electrobun", "window_state", "sidecar_rpc"].map(name =>
		[src + "sdks/zig/" + name + ".zig", "package/scripts/stage-zig-sdk.mjs"]),
	[src + "config/ElectrobunConfig.ts", "@Resources/launch-associations.json"],
	["@Resources/launch-associations.json", src + "extractor/launch_associations.zig"],
	...["extractor/main.zig", "extractor/installed-launch.zig", "extractor/installed-shell-open.c",
		"launcher/main.zig", "core/launch.zig"].map(name =>
		[src + name, installerTest]),
	["@Resources/sidecars/sidecars.json", deltaTest],
	[src + "core/sidecar_manifest.zig", deltaTest],
	[src + "extractor/main.zig", deltaTest],
	[src + "extractor/prepare_update.zig", deltaTest],
	[src + "launcher/main.zig", src + "launcher/arguments.integration.test.mjs"],
	[src + "core/save_as.zig", src + "sdks/main/proc/saveAs.ts"],
	[src + "core/save_as.zig", src + "hop/native/save_as.zig"],
];
// Test launches are runtime edges. In particular, the package pin selects
// the compiler used by fixtures even when the script text is unchanged.
// Keep policy fallback on these files as well as reporting affected suites.
const bunHarness = ["test:templates", "test:unit", "test:managed-services", "test:warren", "test:native-symbol-contract"];
const taskConsumers = new Map([
	[checkRelease, ["test:templates"]],
	["scripts/bunny-spark.test.mjs", ["test:templates"]],
	["scripts/accept-published-template.test.mjs", ["test:templates"]],
	[src + "shared/ui-color-picker.test.ts", ["test:templates"]],
	["package/hutch.config.ts", [...bunHarness, "test:warren:browser", "test:vm", "test:core-synchronization"]],
	["package/scripts/run-bun-test.js", bunHarness],
	[vmRunner, ["test:vm"]],
	[odinTemplates, ["test:odin-templates", "test:vm"]],
	[updaterBindings, ["test:updater-unit"]],
	["package/scripts/test-managed-core.mjs", ["test:managed-services"]],
	["package/scripts/test-updater-core.mjs", ["test:managed-services", "test:vm"]],
	[syncRunner, ["test:core-synchronization", "test:vm", "architecture-checks"]],
	[sdkArchitecture, ["sdk-architecture", "architecture-checks"]],
	["package/scripts/warren-dom.browser.test.mjs", ["test:warren:browser"]],
	[desktopRelaunch, ["launcher-arguments", "launcher-relaunch"]],
	// The release Kitchen commands invoke this subprocess via --relaunch-check.
	[sparkRelaunch, ["spark-kitchen"]],
]);
// A fixture can read a production source as text, so preserve fallback for
// sources whose only evidence is one of these test commands.
const fixtureTasks = new Map([
	[linuxCefUnit, ["dev:test"]],
	["package/scripts/verify-linux-elf-abi.test.ts", ["test:linux-abi"]],
	["package/scripts/verify-macho-deployment-target.test.ts", ["test:deployment-target"]],
	["package/scripts/verify-macho-code-signing.test.ts", ["test:signing"]],
	["package/scripts/validate-native-devkit.test.mjs", ["test:devkit-manifest"]],
	["package/scripts/electrobun-version-runtime.test.mjs", ["test:devkit-manifest"]],
	[src + "shared/native-devkit-manifest.test.ts", ["test:devkit-manifest"]],
	...syncContracts.map(file => [file, ["dev:test", "test:vm"]]),
	[updaterLifecycle, ["test:updater-lifecycle", "test:vm"]],
	...[updaterFixture, "package/scripts/updater-lifecycle-host.test.mjs", "package/scripts/updater-lifecycle-target.test.mjs"]
		.map(file => [file, ["test:updater-unit", "test:managed-services", "test:vm"]]),
	[blockerTest, ["test:updater-unit", "test:vm"]],
	["package/scripts/windows-release-validation.test.mjs", ["test:version-bump", "test:vm"]],
	[sdkArchitectureTest, ["dev:test", "test:vm"]],
]);
// login_item is selected per target in extractor/build.zig. Retain both
// candidates here because a Git comparison spans all build targets.
const zigModules = {
	core_synchronization: [src + "core/synchronization.zig"],
	login_item: [src + "core/login_linux.zig", src + "core/login_windows.zig"],
	relaunch: [src + "core/relaunch.zig"],
	rpc: [src + "sdks/zig/sidecar_rpc.zig"],
	electrobun: [src + "sdks/zig/electrobun.zig"],
	electrobun_ui: [src + "ui-core/src/root.zig"],
};

// Preserve the path of every explicit runtime input, including workflow
// definitions, icons and markup. Only source and known text fixtures need
// their blobs read to construct additional dependency edges.
const featureInputs = new Set([...featureEdges.map(([input]) => input), ...portableSidecarInputs, ...browserPackages,
	componentCss, vmGuest, managedLock, blockerScript]);

function snapshot(cwd, commit) {
	const git = (...args) => execFileSync("git", args, { cwd, encoding: "utf8", maxBuffer: 64 << 20 });
	const revision = git("rev-parse", "--verify", "--end-of-options", commit + "^{commit}").trim();
	const records = git("ls-tree", "-rz", "--full-tree", revision).split("\0").filter(Boolean);
	// Track non-source fixture inputs without parsing arbitrary binary blobs.
	const inputPaths = new Set();
	const entries = records.map(record => {
		const i = record.indexOf("\t");
		const [mode, , oid] = record.slice(0, i).split(" ");
		const file = record.slice(i + 1);
		if (file.startsWith("templates/") || featureInputs.has(file) || file.startsWith("kitchen/src/spark/") ||
			file.startsWith(uiData) || file.startsWith(webviewFixture) || workflowEntry.test(file)) inputPaths.add(file);
		return { file, mode, oid };
	}).filter(({ file, mode }) => (source.test(file) || dataFixtures.has(file) || file === packageManifest ||
		file === desktopSetup || desktopWorkflows.has(file) || file === sparkHostWorkflow || file === packagedWorkflow || file === crossWorkflow ||
		file === uiWorkflow || file === launcherWorkflow || file === perfWorkflow || file === cefAction || file === cefWarmer ||
		file === namespaceAction || file === managedAction || file === desktopPythonAction ||
		file === warmWorkflow || file === webviewWorkflow) && mode.startsWith("100"));
	// Object IDs avoid ambiguous paths and keep newlines out of Git's batch input.
	const data = execFileSync("git", ["cat-file", "--batch"], {
		cwd, input: entries.map(e => e.oid + "\n").join(""), maxBuffer: 64 << 20,
	});
	const files = new Map();
	let start = 0;
	for (const { file, oid } of entries) {
		const end = data.indexOf(10, start);
		const [id, type, size] = data.toString("ascii", start, end).split(" ");
		if (id !== oid || type !== "blob" || !/^\d+$/.test(size)) throw Error("Incomplete Git batch");
		start = end + 1;
		files.set(file, data.toString("utf8", start, start + Number(size)));
		start += Number(size);
		if (data[start++] !== 10) throw Error("Truncated Git blob");
	}
	return { revision, files, inputPaths };
}

// The same action can restore an existing toolchain or provision it from
// the action's Hutch project. Only the latter reads its generated lock.
function managedCompilerChecks(files, consumers, edge, checks, register, commands) {
	const planner = managedDir + "cache.mjs";
	const contract = managedDir + "cache.test.mjs";
	const hutch = managedDir + "hutch.config.ts";
	const toolchain = "package/scripts/verify-release-toolchain.test.mjs";
	if (files.get(toolchain)?.includes('".github/actions/managed-compiler"')) edge(hutch, toolchain);
	const warm = commands(warmWorkflow);
	// The main-only warming job runs the Node contract even for vendor_only.
	if (files.has(contract) && warm.some(line => line.startsWith("node --test ") && line.split(/\s+/).includes(contract))) {
		register(contract, "zig-cache", platforms, contract);
		register(warmWorkflow, "zig-cache", platforms, contract);
	}
	if (!files.has(managedAction)) return;
	const action = commands(managedAction);
	const source = files.get(planner) ?? "";
	if (source && action.includes('node "$GITHUB_ACTION_PATH/cache.mjs" plan')) {
		edge(planner, managedAction);
		if (source.includes("electrobun.config.ts")) edge(managedDir + "electrobun.config.ts", planner);
	}
	const sync = action.includes("hutch electrobun sync --env=dev") && action.includes("node cache.mjs verify") &&
		source.includes(".hutch/dependencies.lock");
	if (sync) {
		edge(hutch, managedLock);
		edge(managedDir + "build.zig", managedLock);
	}
	function invocation(file) {
		return (files.get(file) ?? "").replace(/#.*/g, "").split(/^[ \t]*-[ \t]+(?=(?:name|uses|if|id):)/m)
			.find(step => /^[ \t]*uses:\s*\.\/\.github\/actions\/managed-compiler\s*$/m.test(step));
	}
	const seed = invocation(warmWorkflow);
	if (seed) {
		register(managedAction, "zig-cache", platforms);
		if (sync && /\bseed:\s*['"]?true\b/.test(seed)) register(managedLock, "zig-cache", platforms);
	}
	const packaged = invocation(packagedWorkflow);
	if (packaged) {
		const provision = sync && /\badd-to-path:\s*['"]?true\b/.test(packaged) &&
			action.some(line => line.startsWith("if:") && line.includes("inputs.add-to-path") && line.includes("cache-hit"));
		for (const runner of packagedSidecars.keys()) {
			if (!consumers.get(packagedWorkflow)?.has(runner)) continue;
			edge(managedAction, runner);
			if (provision) edge(managedLock, runner);
		}
	}
	// The VM job and published smoke job each have a separate restore.
	// In the current matrix Linux uses the Namespace cache for smoke.
	for (const [workflow, suite] of desktopWorkflows) {
		const step = invocation(workflow);
		if (!step || !checks.get(workflow)?.some(check => check.suite === suite)) continue;
		const hosted = suite === "desktop-smoke" && step.includes("runner.environment == 'github-hosted'") &&
			files.get(workflow).includes("namespace-profile-linux-x64") && files.get(workflow).includes("namespace-profile-linux-arm");
		register(managedAction, suite, hosted ? ["macos", "win"] : platforms);
	}
	if (invocation(releaseWorkflow)) {
		const release = commands(releaseWorkflow);
		if (release.includes("hutch scripts/test-vm.ts --architecture-only --reuse-devkit"))
			register(managedAction, "architecture-checks", platforms);
		// The packaged sidecar check builds an app through Hutch. Spark
		// Kitchen instead uses the staged JS compiler and vendored Zig.
		if (files.has(sparkSidecars) && release.some(line => line.includes("node " + sparkSidecars + " ")))
			register(managedAction, "spark-sidecars", portableSidecars(files) ? platforms : ["macos"]);
	}
}

// The dispatch builds canaries from published kits. The report workflow
// runs the Python contracts with synthetic receipts, without building apps.
function webviewChecks(files, manual, report, register, edge) {
	const python = new Set(manual.map(line => /^(?:dbus-run-session\s+--\s+)?python3\s+-B\s+(\S+)/.exec(line)?.[1]));
	const runs = file => files.has(file) && python.has(file);
	const measure = runs(webviewDriver);
	const discover = files.has(webviewContract) && report.includes("python3 -B -m unittest discover -s " + perf + "webview");
	if (!measure && !discover) return;
	for (const file of [webviewDriver, webviewContract]) {
		if (measure && runs(file)) {
			register(webviewWorkflow, "webview-performance", ["linux"], file);
			register(file, "webview-performance", ["linux"], file);
		}
		for (const [, name] of (files.get(file) ?? "").matchAll(/^(?:import |from )(\w+)\b/gm)) {
			const module = webviewModules.get(name);
			if (module && files.has(module)) edge(module, file);
		}
	}
	if (discover) {
		register(perfWorkflow, "performance-contracts", ["linux"], webviewContract);
		register(webviewContract, "performance-contracts", ["linux"], webviewContract);
	}
	if (!measure) return;
	const published = appBench + "published.mjs";
	if (manual.some(line => /^import\s*\{\s*stage\s*\}\s*from\s*["']\.\/package\/scripts\/perf\/app\/published\.mjs["']/.test(line)) &&
		manual.some(line => /\bawait stage\(/.test(line)) && files.has(published)) edge(published, webviewDriver);
	if (manual.includes("- uses: ./.github/actions/install-hutch")) edge(".github/actions/install-hutch/action.yml", webviewDriver);
	// As with Studio, a runtime change warrants a comparison using a kit
	// built from that revision. These binaries are verified before timing.
	for (const file of ["launcher/main.zig", "core/main.zig", "native/linux/nativeWrapper.cpp"]) {
		if (files.has(src + file)) edge(src + file, webviewDriver);
	}
}

// Keep workflow changes separate from the narrower inputs to individual
// jobs. For example the desktop driver affects the entire smoke matrix,
// whereas the script that prepares a Windows session only affects Windows.
function workflowChecks(files, consumers, edge) {
	const checks = new Map();
	function register(input, suite, targets, fixture) {
		if (!checks.has(input)) checks.set(input, []);
		checks.get(input).push({ suite, targets, fixture });
	}
	function commands(file) {
		return (files.get(file) ?? "").replace(/#.*/g, "").split("\n")
			.map(line => line.trim().replace(/^(?:-\s+)?run:\s*/, ""));
	}
	function linkCommands(workflow, lines, runners) {
		const argumentsUsed = new Set(lines.filter(line => /^(?:python3?|node)\s/.test(line)).flatMap(line => line.split(/\s+/)));
		for (const runner of runners) {
			// A path-only snapshot cannot exclude a command. A full snapshot
			// must actually launch it, including from the package directory.
			if (files.has(runner) && (!files.has(workflow) || argumentsUsed.has(runner) ||
				argumentsUsed.has(runner.replace(/^package\//, "")))) edge(workflow, runner);
		}
	}
	for (const [workflow, suite] of desktopWorkflows) {
		if (workflow === releaseWorkflow) continue;
		const lines = commands(workflow);
		if (suite === "test:vm") {
			const config = files.get("package/hutch.config.ts") ?? "";
			if (files.has(vmRunner) && /["']test:vm["']\s*:\s*\[\s*["']hutch["'],\s*["']scripts\/test-vm\.ts["']/.test(config) &&
				lines.some(line => /^hutch test:vm(?:\s|$)/.test(line))) register(workflow, suite, platforms, vmRunner);
			continue;
		}
		// Both workflows run the Python contracts and launch the driver via
		// a separate Node harness. Retain each route on its own revision.
		const names = lines.map(line => /^(?:python3?|(?:\/usr\/bin\/caffeinate -diu )?node) scripts\/desktop-smoke\/([\w.-]+)(?:\s|$)/.exec(line)?.[1]);
		for (const name of new Set(names)) {
			if (!["run.mjs", "source-run.mjs", "test_desktop.py", "test_bunny_response.py"].includes(name)) continue;
			const runner = "scripts/desktop-smoke/" + name;
			const body = files.get(runner);
			if (body === undefined) continue;
			const python = name.endsWith(".py");
			if (python && /^(?:import desktop\b|from desktop import )/m.test(body)) edge(smokeDriver, runner);
			// The child driver only participates in this workflow. Walking
			// through run.mjs would reach unrelated fixtures by basename.
			if (!python && /["'](?:scripts\/desktop-smoke\/)?desktop\.py["']/.test(body)) edge(smokeDriver, workflow);
			edge(runner, workflow);
			register(workflow, suite, platforms, python ? runner : undefined);
		}
	}

	// The original launcher workflow exercised Windows before adding a
	// separate POSIX target. Do not expand its Windows checks to every OS.
	const launcher = commands(launcherWorkflow);
	linkCommands(launcherWorkflow, launcher, [ownerProbe]);
	for (const [fixture, suite] of [[src + "launcher/arguments.integration.test.mjs", "launcher-arguments"],
		[windowsLauncher, "test:windows-launcher-identity"], [deltaTest, "headless-installer"]]) {
		if (files.has(fixture) && launcher.some(line => line.startsWith("node --test ") && line.split(/\s+/).includes(path.basename(fixture))))
			register(launcherWorkflow, suite, ["win"], fixture);
	}
	if (files.has(updaterLifecycle) && launcher.some(line => /^node scripts\/test-updater-lifecycle\.mjs\b/.test(line)))
		register(launcherWorkflow, "test:updater-lifecycle", ["win"], updaterLifecycle);
	if (launcher.some(line => /^\(cd package\/src\/core && zig build test-sidecars\b/.test(line)))
		register(launcherWorkflow, "core-sidecars", ["linux", "macos"]);

	// These real template probes run only in the native devkit release job.
	// Register their inputs directly so importing the shared compact fixture
	// from the cross-bundle runner doesn't claim those probes. The normal
	// TypeScript walk follows imports from main.ts (e.g. artwork and cube).
	if (consumers.get(releaseWorkflow)?.has(sparkCompact)) {
		const driver = (files.get(sparkCompact) ?? "").replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "");
		const templates = new Set(Array.from(driver.matchAll(/["'](spark-[\w-]+)["']/g), hit => hit[1]));
		for (const name of ["spark-bunny", "spark-cursor-bunny", "spark-ui-kitchen-sink", "spark-hello-world"]) {
			if (!templates.has(name)) continue;
			for (const part of ["main.ts", "view.html", "style.css"])
				register("templates/" + name + "/" + part, "spark-compact", platforms, sparkCompact);
		}
	}

	// Both the Linux producer and the native consumers execute this script.
	// A standalone cross-bundle run does not require the release job.
	if (files.has(crossRunner) && commands(crossWorkflow).some(line =>
		/^node scripts\/accept-spark-bundles\.mjs (build|run)\b/.test(line))) {
		register(crossWorkflow, "spark-cross-bundle", platforms, crossRunner);
		register(crossRunner, "spark-cross-bundle", platforms, crossRunner);
	}
	const perfCommands = commands(perfWorkflow);
	webviewChecks(files, commands(webviewWorkflow), perfCommands, register, edge);
	linkCommands(perfWorkflow, perfCommands, [zigBench, perf + "windows/zig-build.test.mjs", appBench + "published.mjs", rpcBench]);
	if (perfCommands.some(line => /^python3? -B -m unittest discover -s package\/scripts\/perf\/app$/.test(line) ||
		(line.startsWith("node --test ") && line.includes("package/scripts/perf/*.test.mjs"))))
		register(perfWorkflow, "performance-contracts", ["linux"]);
	if (perfCommands.some(line => /^python -B -m unittest (?:windows_test|discover -s package\/scripts\/perf\/windows)$/.test(line)))
		register(perfWorkflow, "performance-contracts", ["win"]);

	// The composite CEF action runs its own contract before computing the
	// key. Only the hosted secondary builds can consume its restored library.
	const action = commands(cefAction);
	const release = commands(releaseWorkflow);
	const key = files.get(cefKey) ?? "";
	if (action.includes('node "$GITHUB_ACTION_PATH/key.mjs"') && key &&
		release.includes("uses: ./.github/actions/cef-wrapper") &&
		release.some(line => line.startsWith("ELECTROBUN_CEF_WRAPPER_KEY:") && line.includes("steps.cef-wrapper.outputs.key"))) {
		edge(cefKey, cefAction);
		const contract = files.get(cefCacheTest);
		if (action.includes('node --test "$GITHUB_ACTION_PATH/cache.test.mjs"') && contract) {
			edge(cefCacheTest, cefAction);
			// Both workflows are inputs to the release action's own tests.
			if (contract.includes('new URL("action.yml", import.meta.url)')) edge(cefAction, cefCacheTest);
			if (files.has(cefWarmer) && contract.includes('new URL("../../workflows/cef-cache.yml", import.meta.url)'))
				edge(cefWarmer, cefCacheTest);
		}
		// The recipe moved from a hashFiles expression to key.mjs.
		const recipe = action.find(line => line.startsWith("CEF_RECIPE:")) ?? key;
		for (const [, file] of recipe.matchAll(/["'](package\/[\w./-]+\.(?:ts|js|mjs))["']/g)) if (files.has(file)) edge(file, cefKey);
		for (const [label, platform, runner] of [["Windows-ARM64", "win", winCef], ["macOS-X64", "macos", macResources]]) {
			if (!key.includes(label)) continue;
			if (release.includes("hutch scripts/test-vm.ts --architecture-only --reuse-devkit"))
				register(cefAction, "architecture-checks", [platform]);
			if (consumers.get(releaseWorkflow)?.has(runner)) edge(cefAction, runner);
		}
	}
	managedCompilerChecks(files, consumers, edge, checks, register, commands);
	// Only hosted Windows ARM64 runs the cache action. Its Node contract
	// runs on every host of each job that names it in the test command.
	const contract = files.get(desktopPythonTest) ?? "";
	if (commands(desktopPythonAction).includes('node "$env:GITHUB_ACTION_PATH/cache.mjs" plan')) {
		edge(desktopPython + "cache.mjs", desktopPythonAction);
	}
	const reads = new Set(Array.from(contract.matchAll(/["'](?:\.\.\/\.\.\/workflows\/)?([\w-]+\.yml)["']/g), match => match[1]));
	if (reads.has("action.yml")) edge(desktopPythonAction, desktopPythonTest);
	const usePython = "uses: ./" + path.dirname(desktopPythonAction);
	for (const [workflow, suite] of [...desktopWorkflows, [warmWorkflow, "zig-cache"]]) {
		if (workflow !== warmWorkflow && !suite.endsWith("desktop-smoke")) continue;
		const lines = commands(workflow);
		if (files.has(desktopPythonAction) && lines.some(line => line === usePython || line === "- " + usePython)) {
			register(desktopPythonAction, suite, ["win"]);
		}
		if (contract && lines.some(line => line.startsWith("node --test ") && line.split(/\s+/).includes(desktopPythonTest))) {
			register(desktopPythonTest, suite, platforms, desktopPythonTest);
			register(workflow, suite, platforms, desktopPythonTest);
		}
		if (reads.has(path.basename(workflow))) edge(workflow, desktopPythonTest);
	}
	return checks;
}

// Local probes can predate release registration. Check command lines,
// not hashFiles guards, comments or a neighboring step's desktop shell.
function workflowProbeEdges(files, edge) {
	// Only the workflows that actually invoke this helper use it. Source
	// smoke runs under Windows PowerShell directly, outside the Node shell.
	let releaseSetup;
	if (files.has(desktopSetup)) {
		for (const contract of [publicationContract, "package/scripts/test-impact.test.mjs"]) {
			if (!files.get(contract)?.includes(desktopSetup)) continue;
			edge(desktopSetup, contract);
			for (const workflow of desktopWorkflows.keys()) edge(workflow, contract);
		}
		for (const workflow of desktopWorkflows.keys()) {
			const step = files.get(workflow)?.split(/^[ \t]*- name:/m).find(body =>
				body.split("\n").some(line => line.trim().replace(/^run:\s*/, "") === "& ./" + desktopSetup));
			if (!step) continue;
			if (workflow === releaseWorkflow) releaseSetup = step;
			edge(desktopSetup, workflow);
			if (/^[ \t]*shell: node scripts\/ci-desktop-shell\.mjs\b/m.test(step)) edge(desktopShell, workflow);
		}
	}
	let prepared = false;
	for (const step of files.get(releaseWorkflow)?.split(/^[ \t]*- name:/m) ?? []) {
		if (step === releaseSetup) prepared = true;
		for (const line of step.split("\n")) {
			const command = line.trim().replace(/^run:\s*/, "")
				.replace(/^\$\{\{\s*runner\.os == 'Linux' && 'dbus-run-session -- xvfb-run -a ' \|\| ''\s*\}\}\s*/, "")
				.replace(/^(?:ZIG|ELECTROBUN_SPARK_SPIRV)="[^"]*"\s+/, "");
			if (command === "hutch test:cef-debug" && files.has(cefFlags)) edge(releaseWorkflow, cefFlags);
			const probe = /^node\s+((?:templates|scripts)\/[\w./-]+\.mjs)(?:\s|$)/.exec(command)?.[1];
			if (nativeReleaseProbes.has(probe) && files.has(probe)) {
				edge(releaseWorkflow, probe);
				continue;
			}
			const match = /^(?:dbus-run-session\s+--\s+)?(?:xvfb-run\s+-a\s+)?(?:node(?:\s+--test)?|bash|sh|python3(?:\s+-B)?)\s+(?:\.\/)?(?:package\/)?((?:scripts|src)\/[\w./-]+)(?:\s|$)/.exec(command);
			if (!match) continue;
			const runner = "package/" + match[1];
			if (!nativeReleaseProbes.has(runner) || !files.has(runner)) continue;
			edge(releaseWorkflow, runner);
			if ((winDllTasks.has(runner) && /^[ \t]*shell: node \.\.\/scripts\/ci-desktop-shell\.mjs\b/m.test(step)) ||
				((runner === bunAot || runner === sparkCompact) && /^[ \t]*shell: node scripts\/ci-desktop-shell\.mjs\b/m.test(step))) {
				edge(desktopShell, runner);
				if (prepared) edge(desktopSetup, runner);
			}
		}
	}
	if (files.has(linuxCefUnit) && files.get(checkRelease)?.includes("scripts/test-linux-cef-lifecycle.test.mjs")) {
		edge(checkRelease, linuxCefUnit);
	}
	for (const line of files.get(sparkHostWorkflow)?.split("\n") ?? []) {
		const runner = /(?:^|\s)(?:bash|sh|node)\s+(package\/[\w./-]+)/.exec(line.split("#", 1)[0])?.[1];
		if (runner && files.has(runner) &&
			([linuxSpark, sparkSockets, webkitPartitions, webkitLifecycle, aotBridge].includes(runner) || linuxHarness.test(runner))) {
			edge(sparkHostWorkflow, runner);
		}
	}
	const uiCommands = (files.get(uiWorkflow) ?? "").replace(/#.*/g, "");
	// The Linux browser job added the root glob separately. The components
	// glob in older workflows and release.yml never runs these sibling files.
	if (uiCommands.split("\n").some(line => /^\s*(?:run:\s*)?node\s+--test\b/.test(line) &&
		line.split(/\s+/).includes("../browser/gpu-ui/*.test.mjs"))) {
		for (const file of files.keys()) if (gpuUiTest(file)) edge(uiWorkflow, file);
	}
	for (const [, name] of uiCommands.matchAll(/\bnode\s+(test-[\w-]+\.mjs)\b/g)) {
		const runner = browserHop + name;
		if (browserProbes.has(runner) && files.has(runner)) edge(uiWorkflow, runner);
	}
}

// The wrapper manifest is code from a Git revision. Read only the literal
// source lists. Never evaluate it or borrow another revision's target list.
function wrapperEdges(files, edge) {
	const body = files.get(wrapperManifest);
	const roots = { linux: native + "linux/nativeWrapper.cpp", macos: native + "macos/nativeWrapper.mm", win: winDll };
	if (files.get("package/build.ts")?.includes("shared/native-compile-flags")) {
		for (const root of Object.values(roots)) if (files.has(root)) edge(wrapperFlags, root);
	}
	if (body === undefined && !files.has(native + "shared/wgpu_cube.cpp") &&
		!files.get("package/build.ts")?.includes("native-wrapper-build")) return true;
	const link = (source, root) => {
		if (source !== root && files.has(root)) edge(source, root);
	};
	for (const root of Object.values(roots)) link(wrapperManifest, root);
	function readList(text) {
		if (!text) return null;
		let list;
		try { list = JSON.parse(text.replace(/,\s*\]$/, "]")); } catch { return null; }
		return list.every(name => typeof name === "string" &&
			/^(linux|macos|win|shared)\/[\w./-]+\.(cpp|cc|mm)$/.test(name) && files.has(native + name)) ? list : null;
	}
	const shared = readList(/^const\s+shared\s*=\s*(\[[^\]]*\])\s*;/m.exec(body)?.[1]);
	const targets = new Set();
	const declaration = /^export const \w+\s*=\s*plan\(\s*"(linux|macos|win)"\s*,\s*(\[[^\]]*\])\s*\)\s*;/gm;
	for (const [, platform, text] of body?.matchAll(declaration) ?? []) {
		const list = readList(text);
		if (!list?.includes(roots[platform].slice(native.length))) continue;
		targets.add(platform);
		for (const name of [...list, ...(shared ?? [])]) link(native + name, roots[platform]);
	}
	if (shared && targets.size === platforms.length && body.includes("[...files, ...shared]") &&
		!/\bshared\s*(?:\.|\[)/.test(body)) return true;
	// A missing unit, renamed manifest, or generated list cannot establish
	// platform isolation. Retain every native target and flag the uncertainty.
	for (const file of files.keys()) {
		if (file.startsWith(native) && /\.(?:cpp|mm|cc|h|hpp|inc)$/.test(file)) {
			for (const root of Object.values(roots)) link(file, root);
		}
	}
	return false;
}

// The release fuel check reads every source in each selected template.
// Use only a literal slug list from this revision. A dynamic list must
// retain all Spark templates and flag affected inputs for full coverage.
function fuelTemplates(body) {
	if (body === undefined) return new Set();
	const list = /^const\s+slugs\s*=\s*(\[[^\]]*\])\s*;/m.exec(body)?.[1];
	if (!list) return null;
	try {
		const names = JSON.parse(list.replace(/,\s*\]$/, "]"));
		if (names.length && names.every(name => typeof name === "string" && /^[\w-]+$/.test(name))) return new Set(names);
	} catch {}
	return null;
}

// Only narrow a whole file for a single guarded top-level declaration. A
// platform name in a filename or one conditional case in a mixed suite is
// insufficient (many Windows source contracts run on all three hosts).
function unitHosts(body) {
	const declarations = body.match(/^(?:(?:it|test|describe)(?:\.\w+)?|\(.+ \? describe : describe\.skip\))\(.*/gm) ?? [];
	if (declarations.length !== 1) return platforms;
	const [line] = declarations;
	const only = /^(?:it|test|describe)\.skipIf\(process\.platform !== "(linux|darwin|win32)"\)/.exec(line)?.[1];
	if (only) return [{ linux: "linux", darwin: "macos", win32: "win" }[only]];
	if (/^(?:it|test|describe)\.skipIf\(!hasXvfb\)/.test(line) && /const hasXvfb = process\.platform === "linux" &&/.test(body)) return ["linux"];
	if (line.startsWith("(isUnix ? describe : describe.skip)") &&
		/const isUnix =\s*process\.platform === "darwin" \|\| process\.platform === "linux";/.test(body)) return ["linux", "macos"];
	return platforms;
}

// A Node fixture can be checked in before its task, or outlive the command
// that ran it. Resolve these registrations independently in each Git tree.
function scriptContracts(files, consumers) {
	const result = new Map();
	function register(file, suite, targets = platforms) {
		if (!files.has(file)) return;
		if (!result.has(file)) result.set(file, new Map());
		result.get(file).set(suite, targets);
	}
	function nodeTests(source) {
		const paths = new Set();
		for (const line of source.split("\n")) {
			const args = /^\s*(?:run:\s*)?node --test\s+([^#&]+)/.exec(line)?.[1];
			if (args) for (const name of args.trim().split(/\s+/)) paths.add(name);
		}
		return paths;
	}
	const report = nodeTests(files.get(perfWorkflow) ?? "");
	for (const file of files.keys()) {
		if (/^package\/scripts\/test-impact[\w-]*\.test\.mjs$/.test(file) &&
			(report.has("package/scripts/test-impact*.test.mjs") || report.has(file))) {
			register(file, "performance-contracts", ["linux"]);
		}
	}
	const matrix = packagedDirectory + "matrix.test.mjs";
	const packaged = nodeTests(files.get(packagedWorkflow) ?? "");
	if (packaged.has(packagedDirectory + "*.test.mjs") || packaged.has(matrix)) {
		for (const [runner, suite] of packagedSidecars) {
			if (consumers.get(packagedWorkflow)?.has(runner)) register(matrix, suite);
		}
	}
	// Build and VM jobs run these contracts in a separate cache setup step.
	// Keep their evidence out of both the Hutch VM task and secondary checks.
	const steps = name => (files.get(name) ?? "").split(/^[ \t]*- name:/m);
	const callers = [releaseWorkflow, ".github/workflows/test-vm.yml"].flatMap(steps)
		.filter(step => /^\s*(?:- )?uses: \.\/\.github\/actions\/namespace-build-cache\s*$/m.test(step));
	if (callers.length) {
		// The original action was Linux-only. Desktop support added separate
		// Windows and POSIX commands with some shared test files.
		const hosts = callers.every(step => /^\s*if: (?:runner\.os == 'Linux'|matrix\.platform == 'linux')\s*$/m.test(step))
			? ["linux"] : platforms;
		const cache = new Map();
		for (const step of steps(namespaceAction)) {
			const windows = /^\s*if: runner\.os (==|!=) 'Windows'\s*$/m.exec(step)?.[1];
			const targets = windows ? hosts.filter(os => windows === "==" ? os === "win" : os !== "win") : hosts;
			for (const file of nodeTests(step)) {
				if (!targets.length || !file.endsWith(".test.mjs")) continue;
				if (!cache.has(file)) cache.set(file, new Set());
				for (const os of targets) cache.get(file).add(os);
			}
		}
		for (const [file, targets] of cache) register(file, "namespace-cache-contracts", [...targets]);
	}

	const config = files.get("package/hutch.config.ts") ?? "";
	const checks = files.get(checkRelease) ?? "";
	const vm = files.get(vmRunner) ?? "";
	const commandFor = name => config.match(new RegExp('^\\s*"' + name + '":\\s*"([^"]+)"', "m"))?.[1] ?? "";
	const activeVm = vm.replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "");
	const release = checks.match(/const releaseCheckTasks\s*=\s*\[([\s\S]*?)\]\s*as const/)?.[1]
		.replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "") ?? "";
	const runsRelease = /\[\s*"scripts\/check-release\.ts"\s*,\s*"release-vm"\s*\]/.test(activeVm);
	function task(file, name) {
		register(file, name);
		if (name === "test:updater-unit" ? /args:\s*\["test:updater-unit"\]/.test(vm) :
			runsRelease && release.includes('"' + name + '"')) register(file, "test:vm");
	}
	if (/"dev:test":\s*\["hutch",\s*"scripts\/check-release\.ts",\s*"dev"\]/.test(config)) {
		const dev = checks.match(/function createDevTestCommands\b[\s\S]*?^\}$/m)?.[0] ?? "";
		for (const file of ["scripts/dev.test.ts", "scripts/dev-output.test.mjs", "src/browser/hop/test-core-surface.mjs"]) {
			if (dev.includes('"' + file + '"')) task("package/" + file, "dev:test");
		}
	}
	for (const [name, paths] of [
		["test:core-host-transport", [path.relative("package", coreHostTransport)]],
		["test:template-publisher", ["../scripts/publish-templates.test.mjs"]],
		["test:version-bump", ["scripts/version-config.test.mjs", "scripts/release-publication-contract.test.mjs", "scripts/verify-release-toolchain.test.mjs"]],
		["test:updater-unit", ["scripts/test-wgpu-templates.test.mjs"]],
	]) {
		const tests = nodeTests(commandFor(name).replaceAll("&&", "\n"));
		for (const file of paths) if (tests.has(file)) task(path.join("package", file), name);
	}
	// Mirror run-bun-test.js and resolveTestArgs in run-cottontail-test.js.
	// Directory expansion excludes node:test. Explicit paths pass through.
	function bunFiles(command, visit) {
		const roots = command.split("&&")
			.flatMap(step => step.trim().match(/^node scripts\/run-bun-test\.js\s+(.+)$/)?.[1].split(/\s+/) ?? [])
			.filter(root => /^[\w./-]+$/.test(root)).map(root => path.join("package", root).replace(/\/$/, ""));
		if (!roots.length) return;
		for (const [file, body] of files) {
			if (!unitFixture.test(file) || !roots.some(root => root === file ||
				(file.startsWith(root + "/") && !/\bfrom\s+["']node:test["']/.test(body)))) continue;
			visit(file, file === textBitmap ? ["macos"] : unitHosts(body));
		}
	}
	const unit = config.match(unitTask)?.[2] ?? "";
	const runsUnit = /\bcommand:\s*hutchBinary,\s*args:\s*\[\s*["']test:unit["']\s*\]/.test(activeVm);
	function unitFile(file, hosts = platforms) {
		register(file, "test:unit", hosts);
		if (runsUnit) register(file, "test:vm", hosts);
	}
	bunFiles(unit, unitFile);
	bunFiles(commandFor("test:managed-services"), (file, hosts) => register(file, "test:managed-services", hosts));
	// Some Node fixtures excluded by directory expansion are explicitly
	// invoked by the chained native tasks, before any platform-specific code.
	if (/&&\s*\$\{nativeUnitFixtureCommands\}/.test(unit)) {
		const tail = config.match(/const nativeUnitFixtureCommands\s*=\s*\[([\s\S]*?)\]\.map\(\(task\) => `hutch \$\{task\}`\)\.join\(" && "\)/)?.[1] ?? "";
		for (const [, name] of tail.matchAll(/"(test:[\w-]+)"/g)) {
			for (const file of nodeTests(commandFor(name).replaceAll("&&", "\n"))) unitFile(path.join("package", file));
		}
	}
	// Secondary jobs run selected files explicitly, never the full unit task.
	const architecture = activeVm.match(/function createArchitectureTestCommands\b[\s\S]*?^\}$/m)?.[0] ?? "";
	for (const [, file] of architecture.matchAll(/args:\s*\["scripts\/run-bun-test\.js",\s*"(src\/[\w./-]+)"\]/g)) {
		register("package/" + file, "architecture-checks");
	}
	// The push preflight exercises a headless subset. The VM executes it
	// through the complete unit suite, never as a second preflight task.
	const desktopFiles = config.match(/const desktopContractTests\s*=\s*\[([\s\S]*?)\];/)?.[1] ?? "";
	if (/"test:desktop-contracts":\s*`node scripts\/run-bun-test\.js \$\{desktopContractTests\.join\(" "\)\}`/.test(config)) {
		for (const file of ["package/hutch.config.ts", "package/scripts/run-bun-test.js", checkRelease]) {
			register(file, "test:desktop-contracts");
		}
		for (const [, file] of desktopFiles.matchAll(/"(src\/[\w./-]+\.test\.ts)"/g)) {
			register("package/" + file, "test:desktop-contracts");
		}
	}
	const kitchen = files.get("kitchen/hutch.config.ts") ?? "";
	const tooling = kitchen.match(/const tooling\s*=\s*\[([\s\S]*?)\]\.join/)?.[1] ?? "";
	if (/^\s*"node --test [^"]*\bscripts\/zig-observations\.test\.mjs"/m.test(tooling)) {
		const file = "kitchen/scripts/zig-observations.test.mjs";
		for (const name of ["test:tooling", "test:tooling:release-vm"]) {
			if (!new RegExp('^\\s*"' + name + '":\\s*`\\$\\{tooling\\}', "m").test(kitchen)) continue;
			register(file, name);
			if (vm.includes('"' + name + '"')) register(file, "test:vm");
		}
	}
	return result;
}

// This contract enumerates names and reads each workflow directly. A path
// in a comment or a check for a particular named workflow isn't this scan.
function readsWorkflowDirectory(source) {
	const body = source.replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "");
	return /\bdirectory\s*=\s*new URL\(\s*["']\.\.\/\.\.\/\.github\/workflows\/["']\s*,\s*import\.meta\.url/.test(body) &&
		/\breaddirSync\(\s*directory\s*\)\.filter\(\s*(\w+)\s*=>\s*\1\.endsWith\(\s*["']\.yml["']\s*\)\s*\)/.test(body) &&
		/\breadFileSync\(\s*new URL\(\s*filename\s*,\s*directory\s*\)/.test(body);
}

// Limit candidate edges before de-duplication. Reading a fixture by basename
// can fan out to many files, even when very few unique edges would survive.
const denseGraph = new Error("Too many dependency edges. No advisory evidence. Retain full coverage.");
function reverseGraph(files, inputPaths, includes) {
	let remainingEdges = 100_000;
	const consumers = new Map();
	function edge(input, output) {
		if (--remainingEdges < 0) throw denseGraph;
		if (!consumers.has(input)) consumers.set(input, new Set());
		consumers.get(input).add(output);
	}
	const knownWrappers = wrapperEdges(files, edge);
	for (const [input, output] of externalEdges) edge(input, output);
	// A new host or fixture must not be attributed to a revision before it existed.
	// The surface checks read SDK text relative to import.meta.url. The Core
	// inventory used to live in the combined browser check alone.
	if (files.has(sparkSurface)) {
		for (const file of ["main/index.ts", "main/core/Utils.ts"]) edge(src + "sdks/" + file, sparkSurface);
		for (const file of browserPackages) edge(file, sparkSurface);
	}
	if (files.has(coreSurface) || files.has(sparkSurface)) {
		edge(src + "sdks/zig/electrobun.zig", files.has(coreSurface) ? coreSurface : sparkSurface);
	}
	for (const [input, output] of featureEdges) if (files.has(output)) edge(input, output);
	// The component guest is checked in, but generated from the sibling
	// AssemblyScript fixture. Track its path without parsing the Wasm blob.
	if (inputPaths?.has(vmGuest)) edge(src + "hop/native/fixture/component-vm/fixture.ts", vmGuest);
	workflowProbeEdges(files, edge);
	for (const line of files.get(packagedWorkflow)?.split("\n") ?? []) {
		const runner = /\bnode\s+(package\/scripts\/packaged-sidecars\/\w+\.mjs)\b/.exec(line.split("#", 1)[0])?.[1];
		if (packagedSidecars.has(runner) && files.has(runner)) edge(packagedWorkflow, runner);
	}
	const checks = workflowChecks(files, consumers, edge);
	const contracts = scriptContracts(files, consumers);
	const publicationScan = contracts.get(publicationContract)?.has("test:version-bump") &&
		readsWorkflowDirectory(files.get(publicationContract));
	const contractImports = new Map();
	// The version check reads manifests and lockfiles assembled with join().
	// Track paths from that revision, including Cargo files read by its helper,
	// without treating every JSON or lockfile as executable source.
	const identityTest = "package/scripts/version-config.test.mjs";
	const identitySource = files.get(identityTest) ?? "";
	function identityInputs(body, consumer) {
		const joins = /\bjoin\(\s*repositoryRoot\s*,\s*((?:["'][\w.-]+["']\s*,?\s*)+)\)/g;
		for (const [, args] of body.matchAll(joins)) {
			const pieces = [...args.matchAll(/["']([\w.-]+)["']/g)].map(match => match[1]);
			if (pieces.length < 2 || pieces.some(name => name === "." || name === "..")) continue;
			const input = pieces.join("/");
			if (files.has(input) || inputPaths?.has(input)) edge(input, consumer);
		}
	}
	identityInputs(identitySource, identityTest);
	const identityHelper = "package/scripts/version-config.mjs";
	if (/\bcreateRustSdkVersionUpdates\(\s*repositoryRoot\s*,/.test(identitySource)) {
		identityInputs(files.get(identityHelper) ?? "", identityHelper);
	}
	if (files.has(packagedParents)) {
		for (const input of files.keys()) {
			if (/^package\/src\/sdks\/go\/[^/]+\.go$/.test(input) && !input.endsWith("_test.go")) edge(input, packagedParents);
		}
	}
	for (const [runner, slugs] of sceneTemplates) {
		const body = files.get(runner);
		if (body === undefined) continue;
		for (const slug of slugs) {
			const dir = "templates/spark-" + slug + "/";
			edge(dir + "artwork.ts", runner);
			// The radiance test supplies its own main module.
			if (runner !== "templates/test-radiance.mjs") edge(dir + "main.ts", runner);
		}
		for (const name of ["index.ts", "thunder.ts", "thumper.ts"]) {
			if (body.includes(name)) edge(src + "sdks/hop/" + name, runner);
		}
	}
	const fuel = fuelTemplates(files.get(sparkFuel));
	// The guest compiler reads a fixed list from each Spark template. HTML
	// is recorded by path only, so it never enters the source parser below.
	if (files.has(sparkTemplates)) {
		for (const input of inputPaths ?? []) {
			if (/^templates\/spark-[^/]+\/view\.html$/.test(input)) edge(input, sparkTemplates);
		}
	}
	if (files.has(sparkSidecars) && portableSidecars(files)) {
		for (const input of portableSidecarInputs) edge(input, sparkSidecars);
		edge(stageSdk, sparkSidecars);
	}
	// Some tests read source or compile a fixture via paths assembled from fragments.
	// Use all matching filenames as an overestimate and report these tests as evidence.
	const byName = new Map();
	const bundles = webviewModules.get("bundles");
	const copyFixture = /^\s*shutil\.copytree\(FIXTURE,\s*project\)/m.test(files.get(bundles) ?? "");
	if (copyFixture) {
		for (const input of inputPaths ?? []) if (input.startsWith(webviewFixture) && !files.has(input)) edge(input, bundles);
	}
	for (const file of files.keys()) {
		// The packaged WebView workload is copied as a directory. Its main.ts
		// and electrobun.config.ts are unrelated to other template fixtures.
		if (file.startsWith(webviewFixture)) {
			if (copyFixture) {
				edge(file, bundles);
				if (/\bfrom\s*["']electrobun\/main["']/.test(files.get(file))) edge(src + "sdks/main/index.ts", file);
				if (/\bfrom\s*["']electrobun\/view["']/.test(files.get(file))) edge(src + "browser/index.ts", file);
			}
			continue;
		}
		// These actions share cache and manifest names with unrelated projects.
		// Follow exact imports and workflow commands instead of basename guesses.
		if (file.startsWith(managedDir) || file.startsWith(desktopPython)) continue;
		const name = path.basename(file);
		if (!byName.has(name)) byName.set(name, []);
		byName.get(name).push(file);
	}
	for (const [file, body] of files) {
		if (file === compactAbi) {
			// This translation unit is compiled only by the portable SDK fixture.
			if (files.get(nativeBuildTest)?.includes("compact/host_test.cpp")) edge(file, nativeBuildTest);
		} else if (file.startsWith(compactDir) && files.has(sparkCompact)) edge(file, sparkCompact);
		// Zig imports are parsed below. Go compiles sibling files, and the other
		// Kitchen mains import native observation modules by package name.
		const kitchen = /^kitchen\/src\/(go|rust|odin)\/(.+)\.(go|rs|odin)$/.exec(file);
		if (kitchen && !kitchen[2].endsWith("_test") && kitchen[2] !== "main") {
			const main = "kitchen/src/" + kitchen[1] + "/main." + kitchen[3];
			if (files.has(main)) edge(file, main);
		}
		// Only the newer Linux parent check compiles a fake against Dawn headers.
		// The Metal hook loads the library staged from the same dependency pin.
		if ((file === linuxCefParent && body.includes("vendors/wgpu/")) ||
			(file === metalPresenters && body.includes("ELECTROBUN_UI_TEST_DAWN"))) {
			edge(src + "shared/build-dependencies.ts", file);
		}
		if (files.has(wgpuTemplates) && /^package\/src\/sdks\/go\/[^/]+\.go$/.test(file) &&
			!file.endsWith("_test.go")) edge(file, wgpuTemplates);
		if (files.has(odinTemplates) && /^(?:kitchen|templates\/odin-[^/]+)\/src\/odin\/.+\.odin$/.test(file)) {
			edge(file, odinTemplates);
		}
		// Request the wake/idle diagnostic only in a revision containing
		// that fixture. It exercises the contract with a synthetic guest.
		if (file === sceneSource && body.includes("THUNDER_SCENE_WAIT")) {
			for (const input of [uiHost, src + "hop/native/child_ui.zig", src + "hop/native/surfaces.zig",
				src + "sdks/hop/index.ts", "templates/spark-clouds/main.ts"]) edge(input, file);
		}
		if (file.startsWith("templates/spark-") && files.has(sparkTemplates) &&
			sparkTemplateSources.includes(path.basename(file))) edge(file, sparkTemplates);
		if (files.has(sparkFuel) && file.endsWith(".ts") && !/\.(config|test)\.ts$/.test(file)) {
			const template = /^templates\/spark-([^/]+)\/[^/]+$/.exec(file);
			if ((template && (!fuel || fuel.has(template[1]))) || /^package\/src\/sdks\/hop\/[^/]+$/.test(file)) edge(file, sparkFuel);
		}
		// The staged CLI bundles these files as a virtual AssemblyScript SDK.
		if (file === browserHop + "sdk-files.js") {
			for (const [, name] of body.matchAll(/["']([\w-]+\.ts)["']/g)) edge(src + "sdks/hop/" + name, file);
		}
		// The ray fixture used to be compiled only by Kitchen on the Mac.
		// Include Linux's shared shader artifact only where it builds the fixture.
		if (file === stageShaders && body.includes("compileRayFixture")) {
			for (const input of ["compile.py", "query.wgsl"]) edge(src + "hop/native/ray/" + input, file);
		}
		// Thunder's Linux backend consumes WGSL literals extracted from browser
		// modules. Local and pre-staged bytecode produce the same C++ include.
		if (file === spirv) {
			for (const name of ["thunder.js", "indexed-renderer.js"]) {
				if (body.includes(name)) edge(browserHop + name, file);
			}
			if (body.includes("shader.inc") && files.get(nativeBuild)?.includes("spirv.py")) edge(file, vulkanInclude);
			// The standalone scene fragment is not compiled into the runtime.
			if (body.includes("fixture/scene/shade.wgsl")) {
				if (files.has(spirvTest)) edge(sceneFragment, spirvTest);
				if (files.get(sceneIdle)?.includes("spirv.py")) edge(sceneFragment, sceneIdle);
			}
		}
		if (file === spirvTest && body.includes("import spirv")) edge(spirv, file);
		if (file === sceneIdle && body.includes("spirv.py")) edge(spirv, file);
		if (file === src + "hop/native/vulkan_backend.h" && body.includes('"shader.inc"')) edge(vulkanInclude, file);
		// stageZigSdk copies the entire UI module and a fixed list of native
		// files. Read that revision's staging list without loading its JS.
		if (file === stageSdk) {
			for (const [, name] of body.matchAll(/["']([\w./-]+\.(?:zig|mm|cpp|h|py))["']/g)) {
				for (const dir of ["hop/native/", "sdks/zig/"]) {
					const input = src + dir + name;
					if (files.has(input)) edge(input, file);
				}
			}
		}
		if (file === stageSdkTest) {
			// The projected SDK used the guest before it also ran the host tests.
			if (body.includes("aot/guest.zig")) local("../src/hop/native/aot/guest.zig");
			if (body.includes("fixture/component-vm/fixture.wasm")) edge(vmGuest, file);
			if (files.has(vmTest) && body.includes("component_vm_test.zig")) edge(vmTest, file);
		}
		if (file.startsWith(src + "ui-core/src/") && files.has(stageSdk)) edge(file, stageSdk);
		function local(relative) {
			const candidate = path.join(path.dirname(file), relative);
			if (files.has(candidate) || candidate === preload ||
				((candidate === vmGuest || candidate === componentCss || candidate.startsWith(uiData)) && inputPaths?.has(candidate))) {
				edge(candidate, file);
				// The planner itself names other fixtures in its policy. Do not
				// propagate those basename guesses as nested contract imports.
				if (contracts.has(file) || (file.startsWith(updaterApp) && candidate.startsWith(updaterApp))) {
					if (!contractImports.has(candidate)) contractImports.set(candidate, new Set());
					contractImports.get(candidate).add(file);
				}
				return candidate;
			}
		}
		// The managed export fixture bundles a temporary consumer. Resolve
		// only the public specifiers used by the fixture, through this tree's
		// export map, back to the sources it stages under dist/api.
		if (file === src + "shared/devkit-sdk-exports.test.ts" && files.has(packageManifest) &&
			body.includes('join(packageRoot, "package.json")') && body.includes("manifest.exports")) {
			local("../../package.json");
			let exports;
			try { exports = JSON.parse(files.get(packageManifest))?.exports; } catch {
				// The manifest itself still reaches this fixture and policy fallback.
			}
			for (const [, subpath = ""] of body.matchAll(/["']electrobun(\/[\w/-]+)?["']/g)) {
				const target = exports?.["." + subpath];
				if (typeof target === "string" && /^\.\/dist\/api\/sdks\/main\/[\w/-]+\.ts$/.test(target)) {
					local(target.replace("./dist/api/", "../"));
				}
			}
		}
		// The portable compiler is installed by npm ci before the Linux kit.
		if (file === browserHop + "compiler.js" && body.includes("assemblyscript/asc")) {
			for (const input of browserPackages) edge(input, file);
		}
		// The portable test compares both files itself, including in revisions
		// before the template manifest test acquired an early style check.
		if (file === sparkTemplates) {
			if (body.includes("electrobun.css")) edge(componentCss, file);
			if (body.includes("ui-kitchen-sink") && /\bread\(\s*dir\s*,\s*["']style\.css["']/.test(body)) edge(studioCss, file);
		}
		if (file === studioStyles) {
			if (body.includes("../" + componentCss)) edge(componentCss, file);
			if (body.includes("./spark-ui-kitchen-sink/style.css")) {
				edge(studioCss, file);
				// --write regenerates the checked-in starter read by the portable test.
				if (/\bwriteFileSync\(\s*target\s*,/.test(body)) edge(file, studioCss);
			}
		}
		if (file === componentStudio) {
			if (body.includes("ui.wasm")) edge("@ui.wasm", file);
			if (body.includes("Roboto-Subset.ttf")) edge(uiData + "fonts/Roboto-Subset.ttf", file);
		}
		if (file === uiComponents + "layout.test.mjs" && body.includes("electrobun.css")) {
			local("../../../ui-core/src/components/electrobun.css");
		}
		// The updater builds a copy of the selected fixture. Neither its entry
		// point nor the witness compiled in the staged src directory is imported.
		if (file === updaterLifecycle && /\bupdaterLifecycleFixturePath\(\s*packageRoot\s*,/.test(body) &&
			/\bbun:\s*\{\s*directory:\s*["']updater-lifecycle["']/.test(files.get("package/scripts/updater-lifecycle-fixture.mjs") ?? "")) {
			if (files.has(updaterConfig)) edge(updaterConfig, file);
			const witness = updaterApp + "src/witness.c";
			if (files.has(witness) && /["']witness\.c["']\s*,\s*["']-o["']/.test(body)) edge(witness, file);
		}
		if (file === updaterConfig && /\bentrypoint:\s*["']src\/bun\/index\.ts["']/.test(body)) local("src/bun/index.ts");
		if (file === blockerHelper && /\bnew URL\(\s*["']\.\/updater-lifecycle-windows-blocker\.ps1["']/.test(body)) {
			edge(blockerScript, file);
		}
		if ((file.startsWith(uiComponents) && file.endsWith(".test.mjs")) || browserProbes.has(file)) {
			if (body.includes("ui.wasm") || body.includes("SPARK_BROWSER_OUT")) edge("@ui.wasm", file);
			if (body.includes("JetBrainsMono-Regular.ttf")) edge(uiComponents + "JetBrainsMono-Regular.ttf", file);
		}
		if (file === browserHop + "test-window.mjs") {
			local("../gpu-ui/components/surface.js");
			// build-browser.sh copies the font next to ui.wasm. The window probe
			// reads it through kit(), independently of the published browser SDK.
			if (/\bkit\(\s*["']Roboto-Subset\.ttf["']\s*\)/.test(body)) local("../../ui-core/testdata/fonts/Roboto-Subset.ttf");
		}
		if (gpuUiTest(file)) {
			// Root tests read the inputs directly. The kit environment alone
			// doesn't mean a fixture consumes the Wasm module or either font.
			if (body.includes("ui.wasm")) edge("@ui.wasm", file);
			if (body.includes("./components/JetBrainsMono-Regular.ttf")) edge(uiComponents + "JetBrainsMono-Regular.ttf", file);
		}
		if (file === gpuUi + "system-glyphs.test.mjs") {
			// esbuild resolves the adapter beside this test, not components/surface.js.
			if (/\bresolve\(\s*import\.meta\.dirname\s*,\s*["']surface\.js["']/.test(body)) local("surface.js");
			if (/\bresolve\(\s*kit\s*,\s*["']Roboto-Subset\.ttf["']/.test(body)) local("../../ui-core/testdata/fonts/Roboto-Subset.ttf");
		}
		if (file === browserHop + "test-accessibility.mjs") local("runtime.js");
		// Follow local sources and nested shell/Node commands only when
		// registered by that revision's host runner.
		if (file === metalPresenters) {
			for (const [name] of body.replace(/#.*/g, "").matchAll(/\b(?:managed_updates|pointer_passthrough)_macos_test\b/g))
				local(name + ".mm");
		}
		if (file === linuxSpark || file === linuxApplications || file === linuxSparkMenu) {
			const commands = body.replace(/#.*/g, "");
			for (const [, relative] of commands.matchAll(/(?:^|[\s"'=])([\w./-]+\.(?:zig|cpp|sh|mjs))\b/g)) local(relative);
			// The CPU test links bvh.cpp alongside the fixture, outside the include graph.
			if (file === linuxSpark && files.has(rayBatchTest) && commands.includes("ray/bvh.cpp ray/test_batch.cpp")) {
				edge(src + "hop/native/ray/bvh.cpp", rayBatchTest);
			}
			if (file === linuxSparkMenu && commands.includes("-I../../native/shared") && commands.includes("managed_updates_linux_test.cpp")) {
				edge(native + "shared/json_menu_parser.h", src + "hop/native/managed_updates_linux_test.cpp");
			}
		}
		if (file === aotTest && body.includes("fixture/component-vm/fixture.wasm")) edge(vmGuest, file);
		if (file === aotBridge && body.includes("./bridge-test.zig")) local("./bridge-test.zig");
		if (file === src + "hop/native/aot/compile.mjs" && body.includes("'bridge.c'")) local("./bridge.c");
		if (file === retentionTest && /^import cef_output_retention\b/m.test(body)) local("cef_output_retention.py");
		if (file === cefIsolated && /\bpython3 -B -m unittest -q test_cef_output_retention\b/.test(body.replace(/#.*/g, ""))) {
			local("test_cef_output_retention.py");
		}
		// The decoder changed names when PDF support joined PNG capture.
		// Only credit sources actually compiled by this revision's Linux script.
		if (file === cefBuild) {
			const commands = body.replace(/#.*/g, "").replace(/\\\r?\n/g, " ").split("\n");
			for (const line of commands) {
				const [compiler, ...args] = line.trim().split(/\s+/).map(arg => arg.replace(/^["']|["']$/g, ""));
				if (!["${CXX:-c++}", "$CXX", "c++", "clang++", "g++"].includes(compiler)) continue;
				for (const arg of args) if (cefProbes.has(path.join(cefTests, arg))) local(arg);
			}
		}
		// The standalone runner predates the isolated release step. Record the
		// local command as evidence without attributing it to the later suite.
		if (file === cefResources && body.replace(/#.*/g, "").includes("cef_resources_test.cpp")) local("cef_resources_test.cpp");
		if (file === webkitOutput) {
			// Only this compilation resolves <webkit2/webkit2.h> against the fake.
			// Do not connect it to the production header shared by the real wrapper.
			const stub = native + "linux/tests/fake-download/webkit2/webkit2.h";
			const commands = body.replace(/#.*/g, "").replace(/\\\r?\n/g, " ").split("\n");
			if (files.has(webkitDownloadTest) && files.has(stub) && commands.some(line =>
				/(?:^|\s)-I\s*fake-download(?:\s|$)/.test(line) && /\bwebkit_download_session_test\.cpp\b/.test(line))) {
				edge(stub, webkitDownloadTest);
			}
		}
		if (file === linuxRpc) local("rpc.js");
		if (file === asarBench) {
			for (const f of [asarFixture, native + "shared/windows_asar.h"]) {
				if (files.has(f) && body.includes('"' + path.basename(f) + '"')) edge(f, file);
			}
		}
		if (file === webkitPartitions) {
			// The mask loop constructs two compiler arguments from fixture stems.
			for (const [, name] of body.matchAll(/["'](webkit_mask(?:_region)?)["']/g)) {
				local("../src/native/linux/tests/" + name + "_test.cpp");
			}
		}
		if (file === portableCef) {
			// The shared runner assembles its C++ source path from a test name.
			for (const [, name] of body.matchAll(/compileAndRunBehaviorProgram\(\s*["'](\w+_test)["']/g)) {
				local("../native/shared/" + name + ".cpp");
			}
		}
		if (file === linuxAutomation) {
			// Resolve the paths under src. Windows has a nativeWrapper.cpp too.
			for (const [, relative] of body.matchAll(/["']((?:native\/linux|launcher)\/[\w./-]+\.(?:cpp|zig))["']/g)) {
				local("../" + relative);
			}
		}
		if (/\.(c|m|cc|mm|cpp|h|hpp|inc)$/.test(file)) {
			for (const [, relative] of body.matchAll(/^\s*#\s*(?:include|import)\s*"([^"]+)"/gm)) {
				const header = local(relative);
				if (header && includes) {
					// A link edge between two translation units is not a compiler include.
					if (!includes.has(file)) includes.set(file, new Set());
					includes.get(file).add(header);
				}
				// The scene fixture is compiled with -I package/src/hop/native.
				if (file === sceneSource) {
					const input = path.join(src + "hop/native", relative);
					if (files.has(input)) edge(input, file);
				}
			}
		}
		if (file === macWrapperScript) {
			for (const [name] of body.matchAll(/\.\.\/\.\.\/native\/[\w./-]+\.(?:cpp|mm)\b/g)) local(name);
		} else if (file === macResources && body.includes("$P/")) {
			for (const [, relative] of body.matchAll(/\$P\/([\w./-]+\.(?:mm|cpp))\b/g)) {
				const target = path.join(native, "macos", relative);
				if (files.has(target)) edge(target, file);
			}
		} else if (linuxHarness.test(file) || /^package\/scripts\/test-macos-.*\.sh$/.test(file)) {
			for (const [name] of body.matchAll(/[\w.-]+\.(?:cpp|mm)\b/g)) {
				const target = linuxHarness.test(file) ? path.join(path.dirname(file), name) : native + "macos/" + name;
				if (files.has(target)) edge(target, file);
			}
		}
		if (file.endsWith(".zig")) {
			for (const [, dep] of body.matchAll(/@(?:import|embedFile)\s*\(\s*"([^"]+)"/g)) {
				if (dep === "testdata" && file.startsWith(src + "ui-core/src/") && files.has(uiDataModule)) {
					edge(uiDataModule, file);
				} else if (Object.hasOwn(zigModules, dep)) {
					for (const module of zigModules[dep]) edge(module, file);
				} else local(dep);
			}
		}
		if (/\.[mc]?[jt]sx?$/.test(file)) {
			for (const [, relative] of body.matchAll(/\b(?:from|require|import)\s*\(?\s*["'](\.[^"']+)["']/g)) {
				local(relative);
				const stem = relative.replace(/\.js$/, "");
				for (const ext of [".ts", ".tsx", ".js", ".mjs", ".jsx"]) {
					local(stem + ext);
					local(stem + "/index" + ext);
				}
			}
			if (file === coreHostTransport) {
				// The runner spawns these programs by path and builds a temporary
				// library from Core. Other projects also contain a main.zig.
				const code = body.replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "");
				for (const [, name] of code.matchAll(/\bjoin\(\s*packageRoot,\s*["']scripts["'],\s*["']fixtures["'],\s*["']([\w-]+\.ts)["']/g)) {
					local("fixtures/" + name);
				}
				if (/\bjoin\(\s*core,\s*["']main\.zig["']/.test(code)) local("../src/core/main.zig");
				for (const [, name] of code.matchAll(/["'](?:src\/core\/)?(navigation_rules\.zig|updater_spawn\.[ch])["']/g)) {
					local("../src/core/" + name);
				}
			} else if (file === winWrapperTest) {
				// The test traverses the real DLL sources and creates a separate
				// scratch tree. Its synthetic filenames have no other consumers.
				if (files.has(winDll)) edge(winDll, file);
			} else if (winDllTasks.has(file)) {
				// The DLL is injected via ELECTROBUN_NATIVE_WRAPPER_DLL.
				// Resolve cl.exe arguments from packageRoot, not by basename.
				if (files.has(winDll)) edge(winDll, file);
				for (const [, relative] of body.matchAll(/["'](src\/native\/[\w./-]+\.cpp)["']/g)) local("../" + relative);
			} else if (fixture.test(file) && file !== sparkRelaunch && file !== desktopPythonTest && file !== bunAot) {
				// Scratch projects also contain main.ts, main.zig and build.zig.
				// Their explicit edges above avoid selecting unrelated projects.
				for (const [name] of body.matchAll(/[\w.-]+\.(?:ts|js|mjs|zig|cpp|mm|h|go|rs|odin|wgsl|sh)\b/g)) {
					if (skipBasenames.get(file)?.includes(name)) continue;
					// Parse explicit VM test commands above. A filename alone does
					// not establish which of the two release schedules executes it.
					if (file === vmRunner && unitFixture.test(name)) continue;
					for (const input of byName.get(name) ?? []) edge(input, file);
				}
			}
		}
		if (file.startsWith(src + "sdks/hop/")) edge(file, browserBuild);
		if (file.startsWith(src + "native/") && /\/nativeWrapper\.(?:mm|cpp)$/.test(file)) {
			edge(file, src + "shared/native-symbol-contract.test.ts");
		}
	}
	if (consumers.get(linuxCefLifecycle)?.has(vmRunner)) edge(vmRunner, linuxCefLifecycle);
	// A helper can ship with its own tests before packaging imports it.
	const stages = symbolStages.filter(({ module }) => consumers.get(module)?.has(releaseScript));
	for (const { module, binaries, checks } of stages) {
		for (const binary of binaries) edge(binary, module);
		for (const check of checks) if (files.has(check)) edge(module, check);
	}
	return { consumers, stages, knownWrappers, fuel, checks, contracts, contractImports, publicationScan };
}

function report() {
	return { advisoryOnly: true, requiredCoverage: "full", base: null, head: null, changed: [],
		fallback: [], recommendations: [], testFiles: [] };
}

// Retain one predecessor per node. Copying each path as the walk grows
// takes quadratic space on long import chains. Only emit winning paths.
function reasonChain(parents, file) {
	const chain = [];
	for (let cursor = file; cursor !== null; cursor = parents.get(cursor)) chain.push(cursor);
	return chain.reverse();
}

export function analyze(base, head, changed) {
	return analyzeTrees(base, head, changed);
}

// One independent prediction per input, all against the same immutable tree.
// Grouping changes would let one correctly mapped header hide every miss.
export function analyzeInputs(cwd, commit, inputs) {
	const tree = snapshot(cwd, commit);
	const includes = new Map();
	const graph = reverseGraph(tree.files, tree.inputPaths, includes);
	const reports = new Map();
	for (const input of new Set(inputs)) {
		reports.set(input, analyzeTrees(tree, tree, [input], graph));
	}
	return { revision: tree.revision, reports, includes, knownWrappers: graph.knownWrappers };
}

// Keep both trees separate so an old edge cannot be combined with an unrelated new edge.
function analyzeTrees(base, head, changed, singleGraph) {
	const result = { ...report(), base: base.revision, head: head.revision, changed };
	// Policy and analysis limits serve different purposes. A large release
	// still needs every test even when its dependency evidence fits the budget.
	if (!changed.length || changed.length > 500) {
		result.fallback.push("Empty or large diff. Retain full coverage.");
		if (!changed.length) return result;
		if (changed.length > 4096) {
			result.fallback.push("Over 4096 changed paths. No advisory evidence.");
			return result;
		}
	}
	const suites = new Map();
	const tests = new Set();
	const fallback = new Set(result.fallback);
	// Count visited nodes and outgoing edges across both trees, including
	// repeated walks. Discard partial evidence if either tree exceeds a cap.
	let remainingWork = 1_000_000;
	for (const tree of singleGraph ? [head] : [base, head]) {
		const hasUnitTask = unitTask.test(tree.files.get("package/hutch.config.ts") ?? "");
		const studioHosts = platforms.filter(os => os === "macos" || tree.files.has(appBench + (os === "win" ? "windows" : os) + ".py"));
		let graph;
		try {
			graph = singleGraph ?? reverseGraph(tree.files, tree.inputPaths);
		} catch (error) {
			if (error !== denseGraph) throw error;
			result.fallback.push(error.message);
			return result;
		}
		const runsBunAot = graph.consumers.get(releaseWorkflow)?.has(bunAot);
		for (const input of changed) {
			if (!tree.files.has(input) && !tree.inputPaths?.has(input)) continue;
			const parents = new Map([[input, null]]);
			// A workflow's own contents affect the publication check. Changing
			// a tool invoked by that workflow doesn't change what the check reads.
			if (graph.publicationScan && workflowEntry.test(input)) parents.set(publicationContract, input);
			if (!graph.fuel && input.startsWith("templates/spark-") && graph.consumers.get(input)?.has(sparkFuel)) {
				fallback.add("Unresolved Spark fuel template list: " + input);
			}
			if (!graph.knownWrappers && (input.startsWith(native) || input === wrapperManifest || input === "package/build.ts")) {
				fallback.add("Unresolved native wrapper source list: " + input);
			}
			if ((input === "package/build.ts" || input === "package/hutch.config.ts") && tree.files.has(wrapperManifest)) {
				parents.set(wrapperManifest, input);
			}
			// Direct edits to shared packaging affect each active branch. Walking
			// back through its imports would also send ELF changes to Mach-O.
			if (input === releaseScript || input === releaseWorkflow || input === "package/build.ts") {
				for (const { module } of graph.stages) parents.set(module, input);
				for (const runner of graph.consumers.get(releaseWorkflow) ?? []) {
					if (nativeReleaseProbes.has(runner)) parents.set(runner, input);
				}
			}
			// Symbol staging also consumes installer binaries. Only edits to the
			// staging code itself affect this probe through that path.
			if (input === linuxSymbols && graph.stages.some(stage => stage.module === input) &&
				graph.consumers.get(releaseWorkflow)?.has(cefIsolated)) parents.set(cefIsolated, input);
			let classified = false;
			let fixtureMatch = false;
			for (const file of parents.keys()) {
				const consumers = graph.consumers.get(file);
				remainingWork -= 1 + (consumers?.size ?? 0);
				if (remainingWork < 0) {
					result.fallback.push("Dependency walk limit exceeded. No advisory evidence. Retain full coverage.");
					return result;
				}
				let chain;
				function suggest(suite, targets = platforms, fixtureOnly = false, extra) {
					// Primary and secondary jobs are distinct in release.yml. Keep
					// every architecture and the existing ordered Kitchen categories.
					if (suite === "test:vm") record("architecture-checks", targets, fixtureOnly, extra);
					record(suite, targets, fixtureOnly, extra);
				}
				function record(suite, targets, fixtureOnly, extra) {
					if (fixtureOnly) fixtureMatch = true;
					else classified = true;
					for (const platform of targets) {
						const key = platform + "/" + suite;
						const previous = suites.get(key);
						if (!previous || (fixture.test(previous.chain[0]) && !fixture.test(input))) {
							chain ??= reasonChain(parents, file);
							suites.set(key, { suite, platform, revision: tree.revision, chain: extra ? [...chain, extra] : chain });
						}
					}
				}
				for (const suite of taskConsumers.get(file) ?? []) {
					suggest(suite, suite === "test:warren:browser" ? ["linux"] : platforms);
				}
				// A fixture command is useful evidence but cannot classify an otherwise
				// unknown production change on its own. Keep full policy fallback.
				const probe = (suite, targets) => suggest(suite, targets, true);
				for (const { suite, targets, fixture } of graph.checks.get(file) ?? []) {
					probe(suite, targets);
					// A driver that compiles a template exercises its imported modules too.
					if (fixture && (input === file || parents.has(fixture) || file.startsWith("templates/"))) tests.add(fixture);
				}
				if (file === asarBench) {
					// The manual comparison and the Windows suite both execute the
					// archive reader fixture. CI does not run the comparison itself.
					tests.add(asarBench);
					const drivers = graph.consumers.get(asarFixture);
					if (drivers?.has(asarBench) && drivers.has(winUi)) {
						tests.add(asarFixture);
						suggest("test:windows-ui-native", ["win"], true, asarFixture);
					}
				}
				if (packagedSidecars.has(file) && graph.consumers.get(packagedWorkflow)?.has(file)) {
					tests.add(file);
					probe(packagedSidecars.get(file), platforms);
				}
				if (file === aotBridge && tree.files.has(file)) {
					tests.add(file);
					if (graph.consumers.get(sparkHostWorkflow)?.has(file)) probe("spark-host", ["linux"]);
				}
				if (file === aotTest || file === rayBatchTest) {
					tests.add(file);
					if (consumers?.has(linuxSpark)) {
						tests.add(linuxSpark);
						suggest("spark-host", ["linux"], true, linuxSpark);
					}
					continue;
				}
				if (file === cubeRunner) probe("wgpu-cube");
				if (file === macTextTest) probe("macos-text", ["macos"]);
				if (file === macWrapperScript) {
					probe("spark-native-build", ["macos"]);
					continue;
				}
				if (file === textBitmap && !hasUnitTask) {
					tests.add(file);
					for (const suite of ["test:unit", "test:vm"]) probe(suite, ["macos"]);
					continue;
				}
				if (file === uiWorkflow) probe("ui-core");
				if (file === vulkanInclude) probe("spark-native-build", ["linux"]);
				if (file === shaderTest || file === spirvTest) probe("spark-shader-generation", ["linux"]);
				if (browserProbes.has(file) || gpuUiTest(file)) {
					tests.add(file);
					if (graph.consumers.get(uiWorkflow)?.has(file)) probe("ui-core", ["linux"]);
					continue;
				}
				if (file.startsWith(uiComponents) && file.endsWith(".test.mjs")) {
					probe("ui-core", file === uiPanels ? platforms : ["linux"]);
				}
				// The named testdata module is present only in the Zig test build.
				// Do not follow its imports in renderer modules into the shipped SDK.
				if (file === uiDataModule) {
					for (const next of consumers ?? []) {
						if (fixture.test(next)) tests.add(next);
						suggest("ui-core", platforms, true, next);
					}
					continue;
				}
				if (file === componentCss || file.startsWith(uiData) || browserFonts.includes(file) || browserPackages.includes(file)) {
					for (const next of consumers ?? []) if (!parents.has(next)) parents.set(next, file);
					continue;
				}
				// Only the Windows handle tests execute the PowerShell payload.
				// Other systems use the same JS helper for portable assertions.
				if (input === blockerScript && file === blockerHelper) {
					for (const runner of [blockerTest, updaterLifecycle]) {
						if (!consumers?.has(runner) || !/\bstartWindowsUpdateBlocker\(/.test(tree.files.get(runner))) continue;
						tests.add(runner);
						for (const suite of fixtureTasks.get(runner)) suggest(suite, ["win"], true, runner);
						if (runner === updaterLifecycle) suggest("test:windows-signing", ["win"], true, runner);
					}
					continue;
				}
				for (const suite of fixtureTasks.get(file) ?? []) probe(suite);
				const contracts = graph.contracts.get(file);
				for (const [suite, targets] of contracts ?? []) {
					const imported = input === file || graph.contractImports.get(parents.get(file))?.has(file);
					if (suite === "test:managed-services" && !imported) continue;
					if (suite === "test:vm" && file === publicationContract && workflowEntry.test(input)) {
						// Version checks run only in the primary release VM.
						record(suite, targets, true);
					} else if (suite === "test:vm" && (contracts.has("test:unit") || file === coreHostTransport)) {
						// A basename in a source-reading fixture is only unit evidence.
						// Follow real imports into primary VMs without inferring a
						// secondary architecture run of the same file.
						if (imported || file === textBitmap) record(suite, targets, true);
					} else probe(suite, targets);
				}
				if (file === syncBuilder || (syncContracts.includes(file) && tree.files.has(syncBuilder))) {
					probe("windows-core-fixtures", ["linux"]);
				}
				if (file === syncBuilder) probe("architecture-checks", ["win"]);
				if (desktopWorkflows.has(file) && graph.consumers.get(desktopSetup)?.has(file)) {
					probe(desktopWorkflows.get(file), ["win"]);
				}
				if (file === syncComparison) probe("windows-core-comparison", ["win"]);
				if (file === studio) probe("spark-studio", studioHosts);
				if (file === bindingBench || file === perf + "bindings/bench.test.mjs") probe("spark-binding-benchmark");
				if (file === rpcBench || file === perf + "rpc/bench.test.mjs") probe("spark-rpc", ["macos"]);
				if (file === sceneBench || (tree.files.has(sceneBench) &&
					(file === perf + "scene/summary.test.mjs" || file === perf + "run.test.mjs"))) {
					for (const suite of ["spark-scene", "spark-host"]) probe(suite, ["linux", "win"]);
				}
				if (file === zigBench || zigBenchTests.includes(file)) probe("windows-zig", ["win"]);
				// The WebView discovery command is versioned independently above.
				// Windows separately exercises its native probes.
				if ((file.startsWith(perf) && file.endsWith(".test.mjs")) ||
					(file.startsWith(appBench + "test_") && file.endsWith(".py"))) {
					probe("performance-contracts", ["linux"]);
					tests.add(file);
				}
				if (file === appBench + "windows_test.py" || zigBenchTests.includes(file)) {
					probe("performance-contracts", ["win"]);
					tests.add(file);
				}
				if (observationTasks.has(file)) probe(observationTasks.get(file));
				if (file === windowsLauncher) probe("test:windows-launcher-identity", ["win"]);
				if (file === updaterLifecycle) probe("test:windows-signing", ["win"]);
				if (windowsContracts.has(file)) probe("test:windows-release-contract", ["win"]);
				if (file === "package/scripts/windows-signing-test.test.mjs") probe("windows-signing-certificates", ["win"]);
				if (file === metalPresenters) probe("spark-metal-presenters", ["macos"]);
				if (file === macSparkUpdates) probe("spark-managed-updates", ["macos"]);
				if (file === linuxFrame) probe("linux-ui-frame", ["linux"]);
				if (file === linuxX11Source) probe("linux-x11-event-source", ["linux"]);
				if (file === linuxResize) probe("test:linux-window-resize-native", ["linux"]);
				if (file === cefIsolated) probe("cef-isolated", ["linux"]);
				if (file === linuxCefParent) probe("linux-cef-parent", ["linux"]);
				if (file === portableCef) probe("cef-find-session");
				if (file === cefFlags) probe("test:cef-debug");
				if (file === assetBenchmark) probe("asset-read-benchmark", ["linux", "win"]);
				if (file === linuxAutomation && parents.get(file) === viewAssetTest) probe("test:vm", ["linux"]);
				if (file === linuxCefLifecycle) {
					probe("linux-cef-lifecycle", ["linux"]);
					if (consumers?.has(vmRunner)) {
						tests.add(vmRunner);
						suggest("test:vm", ["linux"], true, vmRunner);
					}
				}
				if (file === sparkCompact) {
					if (graph.consumers.get(releaseWorkflow)?.has(file)) {
						tests.add(file);
						probe("spark-compact", compactPlatforms.get(input) ?? platforms);
					}
					if (graph.checks.has(crossRunner) && graph.consumers.get(file)?.has(crossRunner))
						probe("spark-cross-bundle", compactPlatforms.get(input) ?? platforms);
				}
				if (file === compactAbi) {
					tests.add(file);
					if (consumers?.has(nativeBuildTest)) {
						tests.add(nativeBuildTest);
						suggest("spark-sdk", ["linux"], true, nativeBuildTest);
					}
					continue;
				}
				if (file.startsWith(compactDir)) probe("spark-native-build", compactPlatforms.get(input) ?? platforms);
				if (file === sceneIdle) {
					tests.add(sceneIdle);
					probe("spark-scene-idle", ["linux"]);
				}
				if (file === linuxSymbolTest) probe("linux-release-symbols", ["linux"]);
				if (file === macFocus) probe("test:vm", ["macos"]);
				if (file === winWrapperTest) {
					// The Node fixtures run before the platform guard in test:windows-ui-native.
					probe("test:unit");
					probe("test:windows-ui-native", ["win"]);
					if (file === input || input === "package/scripts/windows-ui-wrapper.mjs") probe("test:vm");
				}
				if (file === winUi) {
					probe("windows-native-harness", ["win"]);
					probe("test:windows-ui-native", ["win"]);
					probe("test:vm", ["win"]);
				}
				if (file === nativePresenters) probe("spark-native-presenters", ["linux", "win"]);
				if (file === x11Exposure) probe("spark-x11-exposure", ["linux"]);
				if (file === sparkKitchen) probe("spark-kitchen");
				if (file === sparkSockets) probe("spark-sockets");
				if (file === nativeBuildTest || file === sparkFuel || file === cursorBunny ||
					/^package\/scripts\/(?:stage-spark-sdk|stage-zig-sdk|verify-spark-devkit|spark-bundle)\.test\.mjs$/.test(file) ||
					/^package\/src\/browser\/gpu-ui\/components\/[^/]+\.test\.mjs$/.test(file)) probe("spark-sdk", ["linux"]);
				if (file === nativeBuild || file === stageShaders || file === stageSdk) probe("spark-native-build");
				// Local template validation and acceptance of a published archive
				// are different commands. Include the former even for test-only edits.
				if (file.startsWith("templates/")) probe("test:templates", platforms);
				if (!hasUnitTask && file.startsWith(src + "shared/") && file.endsWith(".test.ts")) probe("test:unit");
				if (winDllTasks.has(file)) probe(winDllTasks.get(file), ["win"]);
				if (file === macLaunch && graph.consumers.get(releaseWorkflow)?.has(file)) probe("macos-launch-events", ["macos"]);
				if (file === macResources) probe("macos-cef-resources", ["macos"]);
				if (file === macRunner) {
					// The macOS symbols check is nested in the native unit command,
					// so a failure appears in the enclosing desktop validation step.
					for (const suite of ["test:macos-native", "test:unit", "test:vm"]) probe(suite, ["macos"]);
				}
				if (file === winRunner || file === "package/scripts/test-windows-native-harness.test.mjs") probe("windows-native-harness", ["win"]);
				if (file === "scripts/test-spark-webview2.mjs") probe("spark-host", ["win"]);
				if (file === webkitPartitions) {
					for (const suite of ["test:linux-webkit-partitions", "test:unit", "test:vm"]) probe(suite, ["linux"]);
				}
				if ((linuxHarness.test(file) && file !== linuxCefParent &&
					(file !== webkitFocus || graph.consumers.get(sparkHostWorkflow)?.has(file))) ||
					file === webkitLifecycle || file === webkitPartitions || file === linuxSpark) {
					probe("spark-host", ["linux"]);
				}
				if (file === sparkTemplates) probe("spark-templates", ["linux"]);
				if (file === src + "browser/hop/test-view-lifecycle.mjs" || file === sparkRunner || file === sparkTemplates ||
					(sceneTemplates.has(file) && file !== cursorBunny) ||
					file === sparkSurface) probe("spark-bindings", ["linux"]);
				if (file === sparkSidecars) suggest("spark-sidecars", portableSidecars(tree.files) ? platforms : ["macos"]);
				if (file === sparkSidecarContract) probe("spark-sidecars");
				if (file === bunAot && runsBunAot) probe("bun-aot", input === desktopSetup ? ["win"] : platforms);
				if (file === ownerProbe) {
					probe("posix-sidecar-owner", ["linux", "macos"]);
					// Launching an isolated ownership check is not a Core source edit.
					if (input === launcherWorkflow) {
						tests.add(file);
						continue;
					}
				}
				if (file === sparkWorker) probe("spark-worker");
				if (file === deltaTest) suggest("headless-installer");
				if (file === src + "launcher/relaunch_fixture.zig" || file === src + "launcher/main.zig") suggest("launcher-relaunch");
				if (file === src + "launcher/arguments.integration.test.mjs") suggest("launcher-arguments");
				if (file === installerTest) suggest("native-installer-lifecycle", ["linux", "win"]);
				if (file === src + "sdks/main/__tests__/sidecar-rpc.app.ts") suggest("sidecar-rpc");
				if (file === src + "core/sidecar_abi.zig") {
					suggest("core-sidecars");
					suggest("sdk-architecture");
				}
				const unitTest = hasUnitTask && unitFixture.test(file);
				if (unitTest || (fixture.test(file) && !desktopWorkflows.has(file)) || linuxHarness.test(file) || cefFixtures.has(file)) {
					if (tree.files.has(file)) tests.add(file);
					// A source-read test can run on another OS without requiring
					// that OS's entire VM. Never treat it as a production import.
					// A filename in a cross-platform inventory does not widen a
					// skipped fixture's own platform guard.
					const guardedUnit = contracts?.get("test:unit")?.length < platforms.length;
					if ((file !== input || guardedUnit) && /\.[mc]?[jt]sx?$/.test(file)) {
						// Follow explicit aggregate test commands, never production code.
						for (const next of consumers ?? []) {
							if ((next === winRunner || next === sparkRunner || next === sparkComponentTests || next === macRunner ||
								packagedSidecars.has(next) || graph.contractImports.get(file)?.has(next) ||
								(file === cefCacheTest && next === cefAction) ||
								(file === linuxKitchenCef && next === linuxCefLifecycle) ||
								(file === linuxCefLifecycle && next === linuxCefUnit) ||
								(file === sdkArchitecture && (next === sdkArchitectureTest || next === sparkSidecars)) ||
								(file === sparkSidecars && next === sparkSidecarContract) ||
								(file === coreSurface && next === sparkSurface) ||
								(file === updaterConfig && next === updaterLifecycle) ||
								(file === updaterLifecycle && next === updaterFixture) ||
								(file === wgpuTemplates && (next === updaterBindings || next === wgpuTemplateTest)) ||
								(file === sparkRays && next === sparkKitchen) ||
								((file === sparkSockets || file === linuxRpc || file === sparkSidecarContract) && next === linuxSpark)) && !parents.has(next)) {
								parents.set(next, file);
							}
						}
						continue;
					}
				}
				const relative = file.startsWith(src) ? file.slice(src.length) : "";
				const unit = file.startsWith(native) && nativeRoot.exec(file.slice(native.length));
				if (unit) {
					if (input === file) fallback.add("Native entry point or exports: " + file);
					if (path.basename(file).startsWith("nativeWrapper.")) {
						if (tree.files.has(cubeRunner)) {
							tests.add(cubeRunner);
							suggest("wgpu-cube", [unit[1]], true, cubeRunner);
						}
						if (runsBunAot) {
							tests.add(bunAot);
							suggest("bun-aot", [unit[1]], true, bunAot);
						}
					}
					// Runtime lookup of the wrapper affects every renderer and language on this OS.
					for (const suite of ["test:vm", "test:unit", "spark-kitchen", "desktop-smoke"]) suggest(suite, [unit[1]]);
					suggest("test:native-symbol-contract", ["linux"]);
				}
				if (/^sdks\/(?:rust|zig|go|odin)\//.test(relative)) {
					suggest("sdk-architecture");
					suggest("test:updater-unit");
				}
				if (!unitTest && relative.startsWith("config/")) suggest("test:unit");
				if (/^(?:launcher|extractor)\//.test(relative)) {
					suggest("test:updater-lifecycle");
					suggest("test:vm");
					suggest("desktop-smoke");
				}
				if (bindings.has(file) || /^(?:sdks\/(?:main\/(?:proc|core)|hop)|hop\/native)\/(?:lifecycle|save[-_]?as|webviewLifecycle|view_lifecycle|file[-_]?drag)\./i.test(relative)) {
					suggest("sdk-architecture");
					suggest("spark-kitchen");
					suggest("test:native-symbol-contract");
				}
				// The CEF and WebKit fixtures share prefixes with the bridge they consume.
				if ((desktopBridge(file) && !cefFixtures.has(file) && file !== webkitDownloadTest &&
					file !== native + "macos/webview_resources_cef.test.mm") || coreFeatures.has(file)) {
					suggest("sdk-architecture");
					suggest("test:updater-unit");
				}
				if (file === input && (abi.test(relative) || coreFeatures.has(file))) fallback.add("Public ABI input: " + file);
				if (relative.startsWith("core/")) {
					for (const suite of ["test:vm", "test:managed-services", "test:core-synchronization",
						"test:native-symbol-contract", "spark-kitchen", "desktop-smoke"]) suggest(suite);
				}
				if (/^(sdks\/|browser\/|preload\/)/.test(relative)) {
					if (!unitTest) {
						suggest("test:unit");
						suggest("test:vm");
					}
					suggest("desktop-smoke");
					suggest("test:native-symbol-contract");
				}
				if (/^(sdks\/(hop|zig)\/|ui-core\/|hop\/|browser\/(gpu-ui|hop)\/)/.test(relative)) {
					for (const suite of ["spark-kitchen", "spark-cross-bundle", "ui-core", "desktop-smoke", "test:vm"]) suggest(suite);
				}
				if (/^(browser\/ui\/|shared\/warren\/)/.test(relative)) {
					suggest("test:warren");
					suggest("test:warren:browser", ["linux"]);
				}
				if (file === "@mobile-browser-kit" || /^(mobile\/|ui-core\/|browser\/(gpu-ui|hop)\/|hop\/)/.test(relative)) {
					suggest("mobile-android-probe", ["linux"]);
					suggest("mobile-ios-probe", ["macos"]);
				}
				if (file.startsWith("templates/spark-")) {
					suggest("spark-cross-bundle");
					suggest("spark-kitchen");
					if (file.startsWith("templates/spark-mobile")) {
						suggest("mobile-android-probe", ["linux"]);
						suggest("mobile-ios-probe", ["macos"]);
					}
				}
				if (file.startsWith("templates/")) {
					suggest("template-acceptance");
					suggest("desktop-smoke");
				}
				for (const next of consumers ?? []) {
					if (next === desktopPythonTest && workflowEntry.test(file) && input !== file) continue;
					// Only imported Python code can change the offline contract.
					// Studio's workloads, the Spark UI host's wrapper contract and
					// the other workflow calling stage() are separate consumers.
					if (next === webviewContract && !webviewCode.has(input)) continue;
					if (next === webviewDriver) {
						if (input === perfWorkflow || parents.get(file) === uiHost) continue;
						if (file === studio && input !== studio &&
							(input !== webviewModules.get("metal") || !/^import metal\b/m.test(tree.files.get(studio)))) continue;
					}
					// A Windows-only setup step does not feed every release job.
					if ((file === desktopSetup || file === desktopShell) && desktopWorkflows.has(next)) {
						suggest(desktopWorkflows.get(next), ["win"], true, next);
						continue;
					}
					// This one VM command is Linux-only. Its enclosing task is
					// already attributed above without selecting other desktops.
					if (file === linuxCefLifecycle && next === vmRunner) continue;
					if (next === studio && studioPlatforms.has(file)) {
						const hosts = studioPlatforms.get(file).filter(os => studioHosts.includes(os));
						if (hosts.length) suggest("spark-studio", hosts, true, next);
						continue;
					}
					// A shared header can reach *both* platform fixtures. Attribute
					// each before the walk de-duplicates their common Node launcher.
					if (next === nativePresenters && presenterPlatforms.has(file)) {
						suggest("spark-native-presenters", [presenterPlatforms.get(file)], true, next);
						tests.add(next);
						continue;
					}
					if (!parents.has(next)) parents.set(next, file);
				}
			}
			if (!classified) fallback.add((fixtureMatch ? "Fixture-only coverage: " : "No mapped suite: ") + input);
		}
	}
	for (const file of changed) {
		if (dataFixtures.has(file) || desktopBridge(file) ||
			[textBitmap, macWrapperScript, native + "macos/ui_text.cpp", wrapperFlags].includes(file) ||
			file.startsWith(native + "shared/wgpu_") || linuxHarness.test(file) ||
			cefFixtures.has(file) || cefDecoderHeaders.has(file) ||
			/^package\/src\/(?:config|extractor|launcher)\//.test(file) ||
			(!file.startsWith(src) && !file.startsWith("templates/")) ||
			(!base.files.has(file) && !head.files.has(file)) ||
			/(?:^|\/)(?:build(?:[-.]|$)|hutch\.config\.|electrobun\.config\.|[^/]*-version\.|build-dependencies\.)/.test(file)) {
			fallback.add("Unknown, build or policy input: " + file);
		}
	}
	result.recommendations = [...suites.values()].sort((a, b) => a.platform.localeCompare(b.platform) || a.suite.localeCompare(b.suite));
	result.testFiles = [...tests].sort();
	result.fallback = [...fallback].sort();
	return result;
}

export function plan(cwd, before, after = "HEAD") {
	try {
		if (!before) throw Error("Explicit successful baseline required");
		const base = snapshot(cwd, before);
		const head = snapshot(cwd, after);
		const changed = execFileSync("git", ["diff", "--no-ext-diff", "--no-renames", "--name-only", "-z",
			base.revision, head.revision, "--"], { cwd, encoding: "utf8", maxBuffer: 8 << 20 }).split("\0").filter(Boolean);
		return analyze(base, head, changed);
	} catch (error) {
		return { ...report(), fallback: ["Cannot compute impact. Retain full coverage. " + error.message.split("\n")[0]] };
	}
}

// Compare against a full run's failed suite groups. No green result can
// authorize skipping tests. Unrecognized groups must appear as misses.
export function compareFailures(report, observed) {
	if (!report.head || observed?.head !== report.head || !Array.isArray(observed.failures) ||
		!observed.failures.every(name => typeof name === "string" && name.length)) {
		throw Error("Expected matching head SHA and an array of failed suite IDs");
	}
	const predicted = new Set(report.recommendations.map(({ platform, suite }) => platform + "/" + suite));
	return { failures: observed.failures, unpredicted: observed.failures.filter(id => !predicted.has(id)) };
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
	const result = plan(process.cwd(), process.argv[2], process.argv[3]);
	if (process.argv[4]) {
		const observed = JSON.parse(readFileSync(process.argv[4], "utf8"));
		result.comparison = compareFailures(result, observed);
	}
	console.log(JSON.stringify(result, null, 2));
}
