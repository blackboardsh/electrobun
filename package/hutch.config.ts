// @hutch cli=0.32.0-canary.16 cottontail=0.7.3

// Architecture validation keeps compiled harnesses, runtime FFI ownership,
// native lifecycle contracts and security boundaries. The complete unit suite
// remains the primary-target/default task.
const nativeUnitTestFiles = [
	"src/shared/menu-commands.test.ts",
	"src/shared/ui-ime.test.ts",
	"src/shared/cef-response-filter.test.ts",
	"src/shared/cef-find-session.test.ts",
	"src/shared/linux-cef-lifecycle.test.ts",
	"src/shared/linux-ui-focus.test.ts",
	"src/shared/linux-global-shortcuts.test.ts",
	"src/shared/native-wrapper-build.test.ts",
	"src/shared/linux-desktop-wm-class.test.ts",
	"src/shared/native-cpp-harness.test.ts",
	"src/shared/native-compile-flags.test.ts",
	"src/shared/bridge-payload-ownership.test.ts",
	"src/shared/partition-context.test.ts",
	"src/shared/dialog-paths.test.ts",
	"src/shared/windows-profile-paths.test.ts",
	"src/shared/windows-unicode-ui.test.ts",
	"src/shared/windows-webview2-permissions.test.ts",
	"src/shared/windows-webview2-initialization.test.ts",
	"src/shared/windows-webview2-lifecycle.test.ts",
	"src/shared/windows-webview2-context-menu.test.ts",
	"src/shared/windows-webview-socket-lifecycle.test.ts",
	"src/shared/windows-webview-bounds.test.ts",
	"src/shared/wgpu-window-close-order.test.ts",
	"src/shared/rpc.test.ts",
	"src/shared/rpcTransport.test.ts",
	"src/browser/hostSocketLimits.test.ts",
	"src/sdks/main/__tests__/ffi-contract.test.ts",
	"src/sdks/main/__tests__/native-text-bitmap.test.ts",
	"src/sdks/main/__tests__/utils-quit-exit-code.test.ts",
	"src/sdks/main/proc/ffiCString.test.ts",
	"src/sdks/main/proc/navigationRules.test.ts",
	"src/sdks/main/proc/eventBridge.test.ts",
	"src/sdks/main/core/SocketEncryption.test.ts",
	"src/sdks/main/core/RpcTransportConfig.test.ts",
	"src/sdks/main/core/BrowserViewHostMessageQueue.test.ts",
	"src/sdks/main/core/windowActivation.test.ts",
	"src/sdks/main/webgpuAdapter.test.ts",
	"src/preload/encryption.test.ts",
];

// Fast, headless checks for native SDK entry points. These run in a clean
// checkout before any devkit, preload or native binary has been built.
const desktopContractTests = [
	"src/shared/linux-x11-geometry.test.ts",
	"src/sdks/main/__tests__/ffi-contract.test.ts",
	"src/sdks/main/__tests__/uiLifecycle.test.ts",
	"src/sdks/main/core/Dock.test.ts",
	"src/sdks/main/core/Lifecycle.test.ts",
	"src/sdks/main/core/NativeImage.test.ts",
	"src/sdks/main/core/Sidecar.test.ts",
	"src/sdks/main/core/WebviewPolicy.test.ts",
	"src/sdks/main/core/desktop.test.ts",
	"src/sdks/main/core/menuOwners.test.ts",
	"src/sdks/main/core/windowActivation.test.ts",
];

// Share the entire native-fixture tail so adding a platform regression to the
// normal unit task also adds it to architecture validation.
const nativeUnitFixtureCommands = [
	"test:webkit-bridge-auth", "test:spell-check", "test:dialog-paths-native",
	"test:linux-dpi-native", "test:linux-x11-geometry-native", "test:linux-webkit-partitions",
	"test:linux-launcher-arguments", "test:wayland-screen-capture-frame-native",
	"test:views-url-native", "test:webview2-permissions", "test:windows-ui-native", "test:macos-native",
].map((task) => `hutch ${task}`).join(" && ");

export default {
	packageManager: "npm",
	scripts: {
		install: ["hutch", "pm", "ci"],
		start: "hutch src/sdks/main/index.ts",
		"check-zig-version": "vendors/zig/zig version",
		"check-rust-version": "vendors/rust/bin/rustc --version",
		"build:dev": "hutch build.ts",
		"build:local": ["node", "scripts/build-local.js"],
		"build:release": "hutch build.ts --release",
		dev: ["hutch", "scripts/dev.ts"],
		"dev:template": ["hutch", "scripts/dev-template.ts"],
		"dev:matrix": ["hutch", "scripts/dev-matrix.ts"],
		"dev:test": ["hutch", "scripts/check-release.ts", "dev"],
		"test:vm": ["hutch", "scripts/test-vm.ts"],
		"test:perf": ["node", "scripts/perf/run.mjs"],
		"clean:templates": ["node", "scripts/clean-template-artifacts.mjs"],
		"preview:installer-ui": "node scripts/preview-installer-ui.mjs",
		"preview:installer-ui:error":
			"node scripts/preview-installer-ui.mjs --error",
		"dev:clean": "cd ../kitchen && rm -rf node_modules vendors/cef && cd ../package && hutch dev",
		"dev:canary": "hutch run install && hutch build:release && cd ../kitchen && hutch run install && hutch electrobun build --env=canary",
		"dev:stable": "hutch run install && hutch build:release && cd ../kitchen && hutch run install && hutch electrobun build --env=stable",
		"build:docs:release": "cd ../docs && hutch run build",
		typecheck:
			"hutch src/preload/build.ts && node node_modules/typescript/bin/tsc --noEmit",
		"typecheck:kitchen": "hutch test scripts/typecheck-kitchen.test.ts ../kitchen/src/tests/rpc-harness-readiness.test.ts ../kitchen/src/test-runner/update-notice.test.ts && hutch scripts/typecheck-kitchen.ts",
		"test:kitchen-artifacts": "node scripts/run-bun-test.js ../scripts/validate-kitchen-artifacts.test.ts ../scripts/upload-kitchen-artifacts.test.ts ../scripts/cleanup-kitchen-legacy-manifests.test.ts",
		"check:release": ["hutch", "scripts/check-release.ts"],
		"pin:latest":
			"hutch self update && cd .. && hutch self pin --recursive && hutch cottontail pin --recursive && node package/scripts/sync-release-toolchain-pins.mjs",
		"push:beta": "hutch check:release && node scripts/push-version.js beta",
		"push:patch": "hutch check:release && node scripts/push-version.js patch",
		"push:minor": "hutch check:release && node scripts/push-version.js minor",
		"push:major": "hutch check:release && node scripts/push-version.js major",
		"push:stable": "hutch check:release && node scripts/push-version.js stable",
		"test:dialog-paths-native": "hutch scripts/test-dialog-paths-native.js",
		"test:linux-launcher-arguments": "node scripts/test-linux-launcher-arguments.mjs",
		"test:linux-cef-idle": "node scripts/test-linux-cef-idle.js",
		"test:linux-webkit-partitions": "node scripts/test-linux-webkit-partitions.mjs",
		"test:linux-dpi-native": "hutch scripts/test-linux-dpi-native.js",
		"test:linux-x11-geometry-native":
			"hutch scripts/test-linux-x11-geometry-native.js",
		"test:linux-window-resize-native":
			"node scripts/test-linux-window-resize-native.js",
		"test:wayland-screen-capture-frame-native":
			"hutch scripts/test-wayland-screen-capture-frame-native.js",
		"test:views-url-native": "hutch scripts/test-views-url-native.js",
		"test:core-host-transport": "node --test scripts/core-host-transport.test.mjs",
		"test:core-synchronization": "node scripts/core-synchronization-stress.mjs",
		"test:windows-ui-native": "node --test scripts/windows-msvc-environment.test.mjs scripts/windows-ui-wrapper.test.mjs && hutch scripts/test-windows-ui-native.js",
		"test:windows-profile-paths": "node scripts/test-windows-profile-paths.mjs",
		"test:windows-webview2-window": "node scripts/test-windows-webview2-window.mjs",
		"test:windows-sessions": "node scripts/test-windows-sessions.mjs",
		"test:windows-browser-behavior": "node scripts/test-windows-browser-behavior.mjs",
		"test:windows-webview-focus": "node scripts/test-windows-webview-focus.mjs",
		"test:windows-cef-lifecycle": "node scripts/test-windows-cef-lifecycle.mjs",
		"test:windows-menus": "node scripts/test-windows-menus.mjs",
		"test:windows-launcher-identity": "node --test src/launcher/windows_process_identity.integration.test.mjs",
		"test:windows-threaded-shutdown": "node scripts/test-windows-threaded-shutdown.mjs",
		"test:webview2-lifecycle":
			"node scripts/run-bun-test.js src/shared/windows-webview2-lifecycle.test.ts src/shared/windows-webview2-initialization.test.ts src/shared/windows-webview2-context-menu.test.ts",
		"test:windows-release-contract": "node --test scripts/windows-release-validation.test.mjs scripts/webview2-runtime.test.mjs scripts/windows-msvc-environment.test.mjs scripts/updater-lifecycle-target.test.mjs scripts/windows-signing-batches.test.mjs scripts/windows-zig-projects.test.mjs",
		"test:windows-ui-native-integration":
			"hutch scripts/test-windows-ui-native.js --require-native-wrapper",
		"test:installer-ui":
			"node scripts/run-bun-test.js src/shared/windows-installer-progress.test.ts",
		"test:desktop-contracts": `node scripts/run-bun-test.js ${desktopContractTests.join(" ")}`,
		"test:unit": `node scripts/run-bun-test.js src/shared src/browser/hostSocketLimits.test.ts src/browser/ui src/sdks/main src/config src/preload && ${nativeUnitFixtureCommands}`,
		"test:unit-native": `node scripts/run-bun-test.js ${nativeUnitTestFiles.join(" ")} && ${nativeUnitFixtureCommands}`,
		"test:warren": "node scripts/run-bun-test.js src/shared/warren/reactive.test.ts src/shared/warren/reactive-containment.test.ts src/shared/warren/reactive-scheduling.test.ts src/browser/ui/__tests__/dom.test.ts",
		"test:warren:browser": "node --test scripts/warren-dom.browser.test.mjs",
		"test:webkit-bridge-auth": "node --test scripts/webkit-bridge-auth.test.mjs",
		"test:native-symbol-contract":
			"node scripts/run-bun-test.js src/shared/native-symbol-contract.test.ts",
		"test:devkit-manifest":
			"node scripts/run-bun-test.js src/shared/native-devkit-manifest.test.ts && node --test scripts/validate-native-devkit.test.mjs scripts/electrobun-version-runtime.test.mjs",
		"test:version-bump":
			"node --test scripts/version-config.test.mjs scripts/release-git.test.mjs scripts/verify-release-version.test.mjs scripts/create-artifact-index.test.mjs scripts/verify-release-assets.test.mjs scripts/release-publication-contract.test.mjs scripts/sync-release-toolchain-pins.test.mjs scripts/verify-release-toolchain.test.mjs scripts/windows-release-validation.test.mjs scripts/windows-binary-architecture.test.mjs",
		"test:linux-native-dialog":
			"node scripts/run-bun-test.js src/shared/linux-native-file-dialog.test.ts && scripts/test-linux-native-file-dialog.sh",
		"test:cef-debug": ["hutch", "scripts/test-cef-remote-debugging.ts"],
		"test:webview2-permissions": [
			"hutch",
			"scripts/test-webview2-permissions.ts",
		],
		"test:macos-inspector-layout": "scripts/test-macos-inspector-layout.sh",
		"test:macos-frame-policy": "scripts/test-macos-frame-policy.sh",
		"test:macos-native": "node scripts/test-macos-native.mjs",
		"test:macos-window-input-os": "node scripts/test-macos-window-input-os.mjs --runtime=bun && node scripts/test-macos-window-input-os.mjs --runtime=cottontail",
		"test:macos-window-display": "node scripts/test-macos-window-display.mjs",
		"test:remote-web-app-template": "node scripts/test-remote-web-app-template.mjs",
		"test:macos-cef-persistence": "node scripts/test-macos-cef-persistence.mjs",
		"test:macos-runtime-regressions": "node scripts/test-macos-runtime-regressions.mjs",
		"test:native-rpc": "node scripts/test-native-rpc.mjs",
		"test:templates": ["hutch", "scripts/check-release.ts", "templates"],
		"test:odin-templates": "node --test scripts/odin-template-sdk.test.mjs && node scripts/test-odin-templates.mjs",
		"test:template-publisher": "node --test ../scripts/publish-templates.test.mjs",
		"test:signing": "node scripts/run-bun-test.js scripts/verify-macho-code-signing.test.ts",
		"test:windows-signing": "node scripts/test-updater-lifecycle.mjs --windows-signing",
		"test:deployment-target": "node scripts/run-bun-test.js scripts/verify-macho-deployment-target.test.ts",
		"test:linux-abi": "node scripts/run-bun-test.js scripts/verify-linux-elf-abi.test.ts",
		"test:linux-extractor": "node scripts/test-linux-adjacent-extractor.mjs",
		"test:linux-hidden-installer": "node scripts/test-linux-adjacent-extractor.mjs --hidden-progress-only",
		"test:macos-uninstaller": "node scripts/test-macos-uninstaller.mjs",
		"test:macos-expanded-lifecycle": "node scripts/test-updater-lifecycle.mjs --macos-expanded --backend=zig",
		"test:macos-expanded-cottontail-lifecycle": "node scripts/test-updater-lifecycle.mjs --macos-expanded --backend=cottontail",
		"test:windows-uninstaller":
			"node scripts/test-windows-uninstaller.mjs",
		"test:updater-unit":
			"node scripts/run-bun-test.js src/sdks/main/core/InstallationConfig.test.ts src/sdks/main/core/InsightsConfig.test.ts src/sdks/main/core/UpdaterFacade.test.ts src/sdks/main/core/UtilsInstalledRoot.test.ts src/sdks/main/core/UtilsQuitApproval.test.ts && node --test scripts/updater-lifecycle-host.test.mjs scripts/updater-lifecycle-target.test.mjs scripts/updater-lifecycle-fixture.test.mjs scripts/updater-lifecycle-windows-blocker.test.mjs scripts/test-wgpu-templates.test.mjs && node scripts/test-updater-core.mjs && node scripts/test-updater-bindings.mjs",
		"test:managed-services":
			"hutch src/preload/build.ts && node scripts/run-bun-test.js src/sdks/main/core/InstallationConfig.test.ts src/sdks/main/core/InsightsConfig.test.ts src/sdks/main/core/UpdaterFacade.test.ts src/shared/naming.test.ts src/shared/devkit-sdk-exports.test.ts && node --test scripts/updater-lifecycle-host.test.mjs scripts/updater-lifecycle-target.test.mjs scripts/updater-lifecycle-fixture.test.mjs && node scripts/test-managed-core.mjs && node scripts/test-updater-core.mjs",
		"test:managed-core": "node scripts/test-managed-core.mjs",
		"test:updater-lifecycle":
			"hutch build:release && node scripts/test-updater-lifecycle.mjs",
		"test:updater-lifecycle:zig":
			"hutch build:release && node scripts/test-updater-lifecycle.mjs --backend=zig",
		"test:updater-lifecycle:zig-install-uninstall":
			"hutch build:release && node scripts/test-updater-lifecycle.mjs --backend=zig --focus=install-uninstall",
		"test:npm-bootstrap":
			"node --test ../npm/electrobun/test/bootstrap.test.mjs ../npm/electrobun/test/package.test.mjs ../npm/scripts/accept-published-bootstrap.test.mjs ../npm/scripts/check-published-bootstrap.test.mjs ../npm/scripts/stage-hutch-release-artifacts.test.mjs scripts/bsdiff-package.test.mjs",
		"test:release-notes": "node scripts/release-notes-contract.test.mjs",
		"test:spell-check": "node --test src/shared/spell-check.test.js",
		"test:macos-spell-check": "scripts/test-macos-spell-check.sh",
		"bump-cef": "hutch scripts/update-cef-version.ts",
	},
};
