import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { analyzeInputs } from "./test-impact.mjs";
import { linuxWrapper, macosWrapper, windowsWrapper } from "./native-wrapper-build.mjs";
import { auditTrace, initializeTrace, readTrace } from "./test-impact-native.mjs";

function fixture(t, files) {
	const root = mkdtempSync(join(tmpdir(), "native impact "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const git = (...args) => execFileSync("git", ["-c", "user.name=test", "-c", "user.email=test@example.com",
		"-c", "commit.gpgsign=false", "-c", "core.autocrlf=false", ...args], { cwd: root, encoding: "utf8" }).trim();
	git("init", "-q");
	const put = (name, text) => {
		const file = join(root, name);
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, text);
	};
	for (const [name, text] of Object.entries(files)) put(name, text);
	git("add", ".");
	git("commit", "-qm", "base");
	return { root, git, put };
}

const native = "package/src/native/";
const wrapper = native + "linux/nativeWrapper.cpp";
const relevant = native + "shared/relevant.h";
const unrelated = native + "shared/unrelated.h";

test("batch predictions isolate each input on the requested commit, including from package cwd", t => {
	const { root, git, put } = fixture(t, {
		[wrapper]: '#include "../shared/relevant.h"', [relevant]: "", [unrelated]: "",
	});
	const revision = git("rev-parse", "HEAD");
	put(wrapper, '#include "../shared/unrelated.h"');
	git("commit", "-qam", "new consumer");
	const batch = analyzeInputs(join(root, "package"), revision, [unrelated, relevant, relevant]);
	assert.equal(batch.revision, revision);
	assert.equal(batch.reports.size, 2);
	assert.deepEqual(batch.reports.get(unrelated).recommendations, []);
	assert.ok(batch.reports.get(unrelated).fallback.length);
	const result = batch.reports.get(relevant);
	assert.equal(result.head, revision);
	assert.deepEqual(result.changed, [relevant]);
	assert.deepEqual(result.recommendations.find(s => s.platform === "linux" && s.suite === "test:vm").chain,
		[relevant, wrapper]);
	assert.equal(result.requiredCoverage, "full");
});

test("clang and GCC depfiles preserve escaped paths and distinguish repository inputs from external files", () => {
	const root = "/path with spaces/repo";
	const name = native + "shared/x y#z$.h";
	const vendor = "package/vendors/override.h";
	const tracked = new Map([wrapper, name, vendor].map(f => [f, f]));
	const bytes = Buffer.from("build/native.o: src/native/linux/nativeWrapper.cpp \\\r\n" +
		" src/native/shared/./x\\ y\\#z$$.h vendors/sdk/header.h /usr/include/stdio.h \\\n" +
		" /path\\ with\\ spaces/repo/package/vendors/override.h ../local/generated.h ../local/generated.h\n");
	const result = readTrace(bytes, { root, platform: "macos" }, tracked);
	assert.equal(result.source, wrapper);
	assert.deepEqual(result.inputs, [wrapper, name, vendor]);
	assert.equal(result.external, 1);
	assert.equal(result.vendors, 1);
	assert.deepEqual(result.untracked, ["local/generated.h"]);
	assert.throws(() => readTrace(Buffer.from("a.o: a.cpp\nb.o: b.cpp\n"), { root, platform: "linux" }, tracked));
});

test("MSVC dependencies use the Windows checkout paths even for mixed case, separators and volumes", () => {
	const root = "C:\\Build Root\\Repo";
	const win = native + "win/nativeWrapper.cpp";
	const tracked = new Map([win, relevant].map(f => [f.toLowerCase(), f]));
	const bytes = Buffer.from("\uFEFF" + JSON.stringify({ Version: "1.2", Data: {
		Source: "\\\\?\\c:\\build root\\repo\\package\\src\\native\\Win\\nativewrapper.cpp",
		Includes: ["C:/BUILD ROOT/repo/package/src/native/win/../shared/Relevant.h",
			"C:\\Build Root\\repo\\Package\\Vendors\\cef\\foo.h", "D:\\SDK\\os.h",
			"C:\\Build Root\\repo-other\\stray.h", "C:\\Build Root\\repo\\package\\src\\generated.h"],
		ImportedModules: [], ImportedHeaderUnits: [],
	} }));
	const result = readTrace(bytes, { root, platform: "win" }, tracked);
	assert.equal(result.source, win);
	assert.deepEqual(result.inputs, [relevant, win]);
	assert.equal(result.external, 2);
	assert.equal(result.vendors, 1);
	assert.deepEqual(result.untracked, ["package/src/generated.h"]);
	assert.throws(() => readTrace(Buffer.from("{}"), { root, platform: "win" }, tracked));
});

function nativeBuild(t, extras = {}) {
	const files = {};
	for (const plan of [linuxWrapper, macosWrapper, windowsWrapper]) {
		for (const unit of plan.units) files["package/" + unit.source] = "";
	}
	const { root, git, put } = fixture(t, {
		...files,
		"package/scripts/native-wrapper-build.mjs": readFileSync(new URL("native-wrapper-build.mjs", import.meta.url), "utf8"),
		"package/scripts/test-wgpu-cube.mjs": "",
		[wrapper]: '#include "../shared/transitive.h"',
		[native + "shared/transitive.h"]: '#include "relevant.h"',
		[relevant]: "", [unrelated]: "", ...extras,
	});
	const directory = join(root, "traces");
	const cwd = join(root, "package");
	const init = () => initializeTrace("linux", directory, "arm64", cwd);
	init();
	for (const { source } of linuxWrapper.units) {
		const includes = "package/" + source === wrapper ? " src/native/shared/transitive.h src/native/shared/relevant.h" : "";
		put("traces/" + source.split("/").pop() + ".d", "output.o: " + source + includes + "\n");
	}
	const audit = () => auditTrace("linux", directory, "arm64", cwd);
	return { audit, init, git, put, directory, cwd };
}

test("each native compile and transitive header has independent suite and graph evidence", t => {
	const { audit, git, put } = nativeBuild(t);
	const result = audit();
	assert.equal(result.status, "matched", JSON.stringify(result));
	assert.equal(result.requiredCoverage, "full");
	assert.equal(result.advisoryOnly, true);
	assert.equal(result.revision, git("rev-parse", "HEAD"));
	assert.equal(result.inputCount, linuxWrapper.units.length + 2);
	assert.equal(result.units.length, linuxWrapper.units.length);
	assert.ok(result.units.every(unit => /^[0-9a-f]{64}$/.test(unit.sha256)));
	assert.ok(result.fallback.length); // Known native policy still retains full coverage.
	put("traces/nativeWrapper.cpp.d", "x.o: src/native/linux/nativeWrapper.cpp src/native/shared/unrelated.h");
	const miss = audit();
	assert.equal(miss.status, "miss");
	assert.deepEqual(miss.missingEdges, [{ input: unrelated, source: wrapper }]);
	assert.deepEqual(miss.missingSuites, [{ input: unrelated, missing: ["test:vm", "architecture-checks", "wgpu-cube"] }]);
	assert.ok(miss.fallback.some(row => row.input === unrelated));
});

test("another wrapper's suite cannot conceal an unmodeled dependency", t => {
	const secondary = native + "linux/global_shortcuts.cpp";
	const { audit, put } = nativeBuild(t, { [secondary]: '#include "../shared/unrelated.h"' });
	put("traces/nativeWrapper.cpp.d", "x.o: src/native/linux/nativeWrapper.cpp src/native/shared/unrelated.h");
	const result = audit();
	assert.equal(result.status, "miss");
	assert.deepEqual(result.missingSuites, []);
	assert.deepEqual(result.missingEdges, [{ input: unrelated, source: wrapper }]);
});

test("stale, partial, ambiguous or untracked compiler evidence stays inconclusive", t => {
	const { audit, init, directory, cwd, put, git } = nativeBuild(t);
	assert.throws(init, /fresh/);
	assert.equal(auditTrace("linux", directory, "x64", cwd).status, "inconclusive");
	put("traces/nativeWrapper.cpp.d", "invalid depfile");
	put("traces/other.d", "b.o: src/native/shared/webview_html.cpp");
	const partial = audit();
	assert.equal(partial.status, "inconclusive");
	assert.ok(partial.issues.some(s => s.includes("Missing trace")));
	assert.ok(partial.issues.some(s => s.includes("duplicate")));
	put("traces/nativeWrapper.cpp.d", "x.o: src/native/linux/nativeWrapper.cpp src/native/generated.h");
	put(wrapper, '#include "../generated.h"');
	const dirty = audit();
	assert.equal(dirty.status, "inconclusive");
	assert.ok(dirty.issues.some(s => s.includes("Changed build")));
	assert.ok(dirty.issues.some(s => s.includes("Untracked")));
	assert.deepEqual(dirty.units.find(u => u.source === wrapper).untracked, [native + "generated.h"]);
	git("commit", "-qam", "new revision");
	const stale = audit();
	assert.equal(stale.status, "inconclusive");
	assert.equal(stale.inputCount, 0);
	assert.ok(stale.issues.some(s => s.includes("another checkout")));
});

test("ambiguous wrapper source lists cannot certify a hit through broad fallback", t => {
	const { audit } = nativeBuild(t, { "package/scripts/native-wrapper-build.mjs": "throw Error('never execute');" });
	const result = audit();
	assert.equal(result.status, "inconclusive");
	assert.ok(result.issues.includes("Unresolved wrapper manifest"));
});
