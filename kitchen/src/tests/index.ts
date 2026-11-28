// Test Index - Exports all test definitions

import type { TestDefinition } from "../test-framework/types";

// Automated tests
import { wgpuFfiTests } from "./wgpu-ffi.test";
import { wgpuAdapterTests } from "./wgpu-adapter.test";
import { babylonAdapterTests } from "./babylon-adapter.test";
import { threeAdapterTests } from "./three-adapter.test";
import { wgpuAdapterExtendedTests } from "./wgpu-adapter-extended.test";
import { rpcTests } from "./rpc.test";
import { windowTests } from "./window.test";
import { windowActivationTests } from "./window-activation.test";
import { navigationTests } from "./navigation.test";
import { utilsTests } from "./utils.test";
import { screenTests } from "./screen.test";
import { sessionTests } from "./session.test";
import { eventsTests } from "./events.test";
import { preloadTests } from "./preload.test";
import { updaterTests } from "./updater.test";
import { sandboxTests } from "./sandbox.test";
import { trayApiTests } from "./tray-api.test";
import { dockTests } from "./dock.test";
import { runtimeTests } from "./runtime.test";
import { opfsTests } from "./opfs.test";
import { nativeUiTests } from "./native-ui.test";
import { appDataProtocolTests } from "./appdata-protocol.test";
import { webview2InitializationTests } from "./webview2-initialization.test";
import { macosCefTests } from "./macos-cef.test";

// Interactive tests
import { dialogTests } from "./interactive/dialogs.test";
import { trayTests } from "./interactive/tray.test";
import { dockInteractiveTests } from "./interactive/dock.test";
import { shortcutTests } from "./interactive/shortcuts.test";
import { notificationTests } from "./interactive/notifications.test";
import { webviewTagTests } from "./interactive/webview-tag.test";
import { clipboardInteractiveTests } from "./interactive/clipboard.test";
import { menuTests } from "./interactive/menus.test";
import { windowEventTests } from "./interactive/window-events.test";
import { chromelessTests } from "./interactive/chromeless.test";
import { multiwindowCefTests } from "./interactive/multiwindow-cef.test";
import { quitTests } from "./interactive/quit-test.test";
import { webviewSettingsTests } from "./interactive/webview-settings.test";
import { webviewCleanupTests } from "./interactive/webview-cleanup.test";
import { wgpuViewTests } from "./interactive/wgpu-view.test";
import { wgpuTagTests } from "./interactive/wgpu-tag.test";
import { fullsizeFrameReproTests } from "./interactive/fullsize-frame-repro.test";
import { permissionTests } from "./interactive/permissions.test";
import { devtoolsLayoutTests } from "./interactive/devtools-layout.test";
import { uiTagTests } from "./interactive/ui-tag.test";
import { uiDomTests } from "./interactive/ui-dom.test";
import { nativeUiInteractiveTests } from "./interactive/native-ui.test";

// Collect all tests
export const allTests: TestDefinition[] = [
  // Automated tests (run in parallel)
  ...rpcTests,
  ...windowTests,
  ...windowActivationTests,
  ...navigationTests,
  ...utilsTests,
  ...screenTests,
  ...sessionTests,
  ...macosCefTests,
  ...eventsTests,
  ...preloadTests,
  ...updaterTests,
  ...sandboxTests,
  ...trayApiTests,
  ...dockTests,
  ...runtimeTests,
  ...opfsTests,
  ...nativeUiTests,
  ...appDataProtocolTests,
  ...webview2InitializationTests,
  ...wgpuFfiTests,
  ...wgpuAdapterTests,
  ...babylonAdapterTests,
  ...threeAdapterTests,
  ...wgpuAdapterExtendedTests,

  // Interactive tests (run sequentially, require user)
  ...dialogTests,
  ...trayTests,
  ...dockInteractiveTests,
  ...shortcutTests,
  ...notificationTests,
  ...webviewTagTests,
  ...clipboardInteractiveTests,
  ...menuTests,
  ...windowEventTests,
  ...chromelessTests,
  ...multiwindowCefTests,
  ...quitTests,
  ...webviewSettingsTests,
  ...webviewCleanupTests,
  ...wgpuViewTests,
  ...wgpuTagTests,
  ...fullsizeFrameReproTests,
  ...permissionTests,
  ...devtoolsLayoutTests,
  ...uiTagTests,
  ...uiDomTests,
  ...nativeUiInteractiveTests,
];

// Export by category for selective running
export const automatedTests: TestDefinition[] = allTests.filter((t) => !t.interactive);
export const interactiveTests: TestDefinition[] = allTests.filter((t) => t.interactive);

// Export individual test suites for reference
export {
  rpcTests,
  windowTests,
  windowActivationTests,
  navigationTests,
  utilsTests,
  screenTests,
  sessionTests,
  eventsTests,
  preloadTests,
  updaterTests,
  sandboxTests,
  trayApiTests,
  dockTests,
  runtimeTests,
  webview2InitializationTests,
  opfsTests,
  wgpuFfiTests,
  wgpuAdapterTests,
  babylonAdapterTests,
  threeAdapterTests,
  wgpuAdapterExtendedTests,
  dialogTests,
  trayTests,
  dockInteractiveTests,
  shortcutTests,
  notificationTests,
  webviewTagTests,
  clipboardInteractiveTests,
  menuTests,
  windowEventTests,
  chromelessTests,
  multiwindowCefTests,
  quitTests,
  webviewSettingsTests,
  webviewCleanupTests,
  wgpuViewTests,
  wgpuTagTests,
  fullsizeFrameReproTests,
  permissionTests,
  devtoolsLayoutTests,
};
