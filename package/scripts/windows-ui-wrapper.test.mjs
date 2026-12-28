import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { resolveWindowsUiWrapper, windowsWrapperInputs } from "./windows-ui-wrapper.mjs";

function fixture(t) {
	const root = mkdtempSync(join(tmpdir(), "windows wrapper "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const native = join(root, "src", "native");
	function put(relative, body = "", seconds = 100) {
		const file = join(root, relative);
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, body);
		utimesSync(file, seconds, seconds);
		return file;
	}
	return { root, native, put };
}

test("automatic selection follows every compilation unit and transitive quoted headers", t => {
	const { root, native, put } = fixture(t);
	const wrapper = put("src/native/win/nativeWrapper.cpp", [
		'#include <Windows.h>', '#include "dawn/webgpu.h"', '#include "include/cef_app.h"',
		'#include "../shared/webview_init.h"', '#include "local.h"',
	].join("\r\n"));
	const html = put("src/native/shared/webview_html.cpp", '#include "html-only.h"');
	const owned = [
		wrapper, html,
		put("src/native/shared/wgpu_cube.cpp", '#include "wgpu_cube.h"'),
		put("src/native/shared/wgpu_status.cpp"),
		put("src/native/shared/wgpu_readback.cpp", '#include "wgpu_readback.h"'),
		put("src/native/shared/wgpu_readback.h", '#include "dawn/webgpu.h"'),
		put("src/native/shared/wgpu_request.cpp", '#include "wgpu_request.h"'),
		put("src/native/shared/wgpu_request.h", '#include "dawn/webgpu.h"'),
		put("src/native/shared/wgpu_cube.h", '#include "dawn/webgpu.h"'),
		put("src/native/shared/webview_init.h", '# include "nested.h"'),
		put("src/native/shared/nested.h", '#include "webview_init.h"'),
		put("src/native/win/local.h", '#include "..\\shared\\nested.h"'),
		put("src/native/shared/html-only.h"),
	];
	put("src/native/shared/unrelated_test.cpp", "", 500);
	put("src/native/linux/local.h", "", 500);
	assert.deepEqual(windowsWrapperInputs(native), new Set(owned));
	const dist = put("dist/libNativeWrapper.dll", "", 200);
	const build = put("src/native/win/build/libNativeWrapper.dll", "", 300);
	assert.equal(resolveWindowsUiWrapper(root), undefined, "automatic selection requires WebView2Loader");
	put("dist/WebView2Loader.dll");
	for (const input of owned) {
		utimesSync(input, 200, 200);
		assert.equal(resolveWindowsUiWrapper(root), dist, input);
		utimesSync(input, 250, 250);
		assert.equal(resolveWindowsUiWrapper(root), build, input);
		utimesSync(input, 350, 350);
		assert.equal(resolveWindowsUiWrapper(root), undefined, input);
		utimesSync(input, 100, 100);
	}
});

test("explicit installed wrappers bypass source timestamps and implicit discovery fails closed", t => {
	const { root, put } = fixture(t);
	const installed = put("installed/libNativeWrapper.dll");
	assert.equal(resolveWindowsUiWrapper(root, "installed/libNativeWrapper.dll"), installed);
	assert.throws(() => resolveWindowsUiWrapper(root, "missing.dll"), /ELECTROBUN_NATIVE_WRAPPER_DLL/);
	put("dist/WebView2Loader.dll");
	assert.equal(resolveWindowsUiWrapper(root), undefined);
	put("dist/libNativeWrapper.dll", "", 300);
	put("src/native/win/nativeWrapper.cpp", '#include "lost.h"');
	put("src/native/shared/webview_html.cpp");
	put("src/native/shared/wgpu_cube.cpp");
	put("src/native/shared/wgpu_request.cpp");
	put("src/native/shared/wgpu_readback.cpp");
	put("src/native/shared/wgpu_status.cpp");
	assert.throws(() => resolveWindowsUiWrapper(root), /lost\.h/);
	assert.equal(resolveWindowsUiWrapper(root, installed), installed);
});

test("the checkout resolves Windows wrapper inputs without vendored CEF, Dawn or WebView2", () => {
	const native = join(import.meta.dirname, "..", "src", "native");
	const inputs = windowsWrapperInputs(native);
	for (const header of ["webview_init.h", "asset_read.h", "webview2_download_session.h"]) {
		assert.ok(inputs.has(join(native, "shared", header)), header);
	}
});
