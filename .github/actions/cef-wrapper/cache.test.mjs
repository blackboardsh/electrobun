import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { wrapperKey } from "./key.mjs";
import { restoreWrapper, stageWrapper } from "../../../package/scripts/cef-wrapper-cache.mjs";

const windows = {
	RUNNER_OS: "Windows", RUNNER_ARCH: "ARM64", CEF_IMAGE: "windows-11-arm",
	CEF_RECIPE: "inputs", ImageVersion: "20261224", VCToolsVersion: "14.52", WindowsSDKVersion: "10.0",
};
const mac = { ...windows, RUNNER_OS: "macOS", RUNNER_ARCH: "X64", CEF_IMAGE: "macos-15-intel" };
const tool = (...argv) => argv.join(" ");

test("main and two release tags share only matching wrapper recipes", () => {
	for (const host of [windows, mac]) {
		const key = wrapperKey(host, tool);
		assert.ok(key);
		for (const GITHUB_REF of ["refs/heads/main", "refs/tags/v1", "refs/tags/v2"]) {
			assert.equal(wrapperKey({ ...host, GITHUB_REF }, tool), key);
		}
		for (const field of ["CEF_IMAGE", "CEF_RECIPE", "ImageVersion"]) {
			assert.notEqual(wrapperKey({ ...host, [field]: "new" }, tool), key);
		}
		assert.notEqual(wrapperKey(host, () => "new CMake"), key);
		assert.equal(wrapperKey({ ...host, CEF_RECIPE: "" }, tool), undefined);
	}
	assert.notEqual(wrapperKey(windows, tool), wrapperKey({ ...windows, WindowsSDKVersion: "11" }, tool));
	assert.equal(wrapperKey({ ...windows, VCToolsVersion: "" }, tool), undefined);
	assert.notEqual(wrapperKey(mac, tool), wrapperKey(mac, (cmd, ...args) => cmd === "xcrun" ? "new SDK" : tool(cmd, ...args)));
	assert.equal(wrapperKey({ ...mac, RUNNER_ARCH: "ARM64" }, tool), undefined);
	assert.equal(wrapperKey({ ...windows, RUNNER_ARCH: "X64" }, tool), undefined);
});

test("staging survives cleanup and rejects mismatched or damaged archives before linking", t => {
	const root = mkdtempSync(join(tmpdir(), "cef-wrapper-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const file = join(root, "wrapper.lib");
	const cache = join(root, "staged");
	const target = join(root, "vendors", "cef", "build", "libcef_dll_wrapper.lib");
	const data = Buffer.from("!<arch>\nfixture");
	writeFileSync(file, data);
	stageWrapper(cache, "arm64/NMake", file);
	rmSync(file);
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), true);
	assert.deepEqual(readFileSync(target), data);
	rmSync(join(root, "vendors"), { recursive: true });
	assert.equal(restoreWrapper(cache, "x64/NMake", target), false);
	assert.equal(restoreWrapper(cache, "arm64/VS", target), false);
	writeFileSync(join(cache, "wrapper"), "!<arch>\ndamaged");
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), false);
	writeFileSync(join(cache, "manifest.json"), "{");
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), false);
	assert.equal(existsSync(target), false);
	writeFileSync(file, "an error page");
	assert.throws(() => stageWrapper(cache, "arm64/NMake", file), /Invalid CEF/);
});

test("only the main warmer saves a wrapper, outside the vendor cleanup tree", () => {
	const warmer = readFileSync(new URL("../../workflows/cef-cache.yml", import.meta.url), "utf8");
	const action = readFileSync(new URL("action.yml", import.meta.url), "utf8");
	assert.match(warmer, /if: github.ref == 'refs\/heads\/main'/);
	assert.doesNotMatch(warmer, /pull_request|workflow_run/);
	assert.match(warmer, /--vendor-cef-only[\s\S]*actions\/cache\/save@/);
	assert.match(action, /actions\/cache\/restore@/);
	assert.doesNotMatch(action, /cache\/save@|restore-keys:/);
	for (const source of [action, warmer]) assert.match(source, /path: \.ci-cef-wrapper/);
});
