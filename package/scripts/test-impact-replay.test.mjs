import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { collect, groupFor, replay, score } from "./test-impact-replay.mjs";
import { analyze } from "./test-impact.mjs";

const run = { id: 10, run_attempt: 1, head_sha: "a".repeat(40), conclusion: "success" };
const timing = { started_at: "2026-11-01T00:00:00Z", completed_at: "2026-11-01T00:00:10Z" };

function job(id, name, step, extra = {}) {
	return { ...timing, id, run_id: 10, head_sha: run.head_sha, run_attempt: 1,
		name, steps: [{ ...timing, name: step, conclusion: "success" }],
		status: "completed", conclusion: "success", ...extra };
}

function matrix() {
	const list = [];
	const add = (name, ...steps) => list.push(job(list.length + 1, name, steps[0], {
		steps: steps.map(name => ({ ...timing, name, conclusion: "success" })),
	}));
	add("warren / browser", "Test DOM reconciliation");
	list[0].steps.push({ ...timing, name: "Test browser selection and interaction state", conclusion: "success" });
	for (const [os, label, primary, secondary] of [
		["windows", "Windows", "windows-2022", "windows-11-arm"],
		["linux", "Linux", "ubuntu-24.04", "ubuntu-24.04-arm"],
		["macos", "macOS", "macos-26", "macos-15-intel"],
	]) {
		const linux = os === "linux";
		const primaryArch = os === "macos" ? "arm64" : "x64";
		add(`Managed SDK and native core (${os}-${primaryArch})`, "Test managed SDKs, native Insights, and lifecycle adapter");
		add(`test-vm / test:vm (${primary})`, linux ? "Run Linux desktop tests" : "Run VM validation (macOS and Windows desktop)");
		for (const arch of ["x64", "arm64"]) {
			const target = os + "-" + arch;
			const runner = arch === primaryArch ? primary : secondary;
			if (target !== "macos-x64") add("ui-core / " + target, "Test", "Compare native and Wasm component frames (CPU)",
				...(target === "linux-x64" ? ["Test component input in WebKit and Chromium"] : []));
			add("build (" + target + ")", linux ? "Test Spark Kitchen with the Linux release devkit" : "Test Spark Kitchen with the release devkit");
			if (target === "linux-x64") list.at(-1).steps.push({ ...timing, name: "Test cross-platform native symbol contracts", conclusion: "success" });
			if (arch !== primaryArch) {
				list.at(-1).steps.push({ ...timing, name: linux ? "Test secondary Linux architecture against release devkit" :
					"Test secondary desktop architecture against release devkit", conclusion: "success" });
			}
			add(`spark-cross-bundle / launch (${runner}, ${target}, ${arch})`, linux ? "Run downloaded Linux bundle on X11" :
				os === "windows" ? "Run downloaded Windows bundle on the interactive desktop" : "Run downloaded desktop bundle");
			add(`desktop-smoke / smoke (${runner}, ${target}, ${os === "windows" ? "x64" : arch})`, `Smoke published templates (${label})`);
			add(`template-acceptance (${runner}, ${target})`, linux ? "Accept published templates on Linux" : "Accept published templates on desktop");
		}
	}
	return list;
}

test("maps by job and step together and leaves infrastructure failures unmapped", () => {
	assert.equal(groupFor("build (windows-11-arm, win32, arm64, win, win)", "Test secondary desktop architecture against release devkit"), "win/architecture-checks");
	assert.equal(groupFor("build (ubuntu-24.04-arm, linux, arm64, linux, linux)", "Test secondary Linux architecture against release devkit"), "linux/architecture-checks");
	const linuxBuild = "build (ubuntu-24.04, linux, x64, linux, linux)";
	assert.equal(groupFor(linuxBuild, "Check the Spark API inventory"), "linux/spark-bindings");
	assert.equal(groupFor(linuxBuild, "Build portable Spark browser kit"), null);
	assert.equal(groupFor("build (macos-26, darwin, arm64, darwin, macos)", "Check the Spark API inventory"), null);
	assert.equal(groupFor("ui-core / macos-arm64", "Test"), "macos/ui-core");
	assert.equal(groupFor("warren / browser", "Test browser selection and interaction state"), "linux/test:warren:browser");
	assert.equal(groupFor("desktop-smoke / smoke (macos-x64)", "Upload screenshots and logs"), null);
	assert.equal(groupFor("build (ubuntu-24.04-arm)", "Test"), null);
	assert.equal(groupFor("ui-core / other", "Test"), null);
});

test("only the Linux Windows fixture contract can be scored in the release producer", () => {
	const producer = "windows-core / build-core-tests";
	const contract = "Test synchronization package contracts";
	assert.equal(groupFor(producer, contract), "linux/windows-core-fixtures");
	for (const step of ["Cross-compile all Windows synchronization fixtures", "Run actions/upload-artifact@v6", contract + " logs"]) {
		assert.equal(groupFor(producer, step), null);
	}
	assert.equal(groupFor(producer + " diagnostic", contract), null);
	assert.equal(groupFor("core-architecture / build-core-tests", contract), null);
	assert.equal(groupFor("build (windows-11-arm)", "Stage the same-run Windows Core fixtures"), null);
});

test("the shared SPIR-V check is attributable only to the Linux x64 shader producer", () => {
	const producer = "Managed SDK and native core (linux-x64)";
	const step = "Test Spark shader generation and stage SPIR-V";
	assert.equal(groupFor(producer, step), "linux/spark-shader-generation");
	for (const command of ["Generate GPU UI SDK shaders", "Upload GPU UI SDK shaders", step + " diagnostics"]) {
		assert.equal(groupFor(producer, command), null);
	}
	for (const job of ["build (linux-x64)", "Managed SDK and native core (linux-arm64)",
		"Managed SDK and native core (macos-arm64)", "Managed SDK and native core (windows-x64)"]) {
		assert.equal(groupFor(job, step), null);
	}
});

test("all pages preserve the first failure after retry and deduplicate carried-forward jobs", () => {
	const failing = job(1, "ui-core / linux-arm64", "Test", { conclusion: "failure",
		steps: [{ name: "Test", conclusion: "failure" }, { name: "Upload", conclusion: "failure" }] });
	const carried = job(2, "ui-core / linux-x64", "Test");
	const result = collect({ ...run, run_attempt: 2 }, [
		{ total_count: 4, jobs: [failing, carried] },
		{ total_count: 4, jobs: [{ ...carried, id: 3, run_attempt: 2 },
			job(4, failing.name, "Test", { run_attempt: 2 })] },
	]);
	assert.equal(result.runnerSeconds, 30);
	assert.equal(result.successfulSteps.length, 2);
	assert.deepEqual(result.failures.map(f => f.group), ["linux/ui-core", null]);
	const r = score({ fallback: ["policy"], recommendations: [] }, result, true);
	assert.equal(r.qualifying, false);
	assert.equal(r.misses.length, 2);
	assert.equal(r.estimatedManualCandidateSeconds, 0);
});

test("Windows release wrapper failures match only the exact registered command on both architectures", () => {
	const steps = [
		["menus", "Verify Windows menu command routing"],
		["browser-behavior", "Verify Windows browser behavior"],
		["webview-focus", "Verify Windows WebView focus"],
		["cef-lifecycle", "Verify Windows CEF teardown and resources"],
	];
	const workflow = ".github/workflows/release.yml";
	const script = name => "scripts/test-windows-" + name + ".mjs";
	const old = { revision: "local", files: new Map(steps.map(([name]) => ["package/" + script(name), ""])) };
	for (const [name, step] of steps) {
		const registered = { revision: "release", files: new Map([...old.files,
			[workflow, "- name: " + step + "\n  working-directory: package\n  run: |\n    node " + script(name)],
		]) };
		const prediction = analyze(old, registered, [workflow]);
		assert.equal(prediction.requiredCoverage, "full");
		assert.deepEqual(prediction.testFiles, ["package/" + script(name)]);
		for (const job of ["build (windows-2022, win32, x64, win, win)", "build (windows-11-arm, win32, arm64, win, win)"]) {
			const failures = steps.map(([, label]) => ({ group: groupFor(job, label) }));
			const scored = score(prediction, { failures, successfulSteps: [], runnerSeconds: 0 }, false);
			assert.equal(groupFor(job, step), "win/test:windows-" + name);
			assert.deepEqual(scored.misses, failures.filter(f => f.group !== "win/test:windows-" + name));
			assert.equal(scored.misses.length, steps.length - 1);
			assert.equal(groupFor(job, step + " diagnostics"), null);
		}
		for (const job of ["build (linux-x64)", "build (macos-arm64)", "test-vm / test:vm (windows-2022)"]) {
			assert.equal(groupFor(job, step), null);
		}
	}
});

test("release subsets match their local fixture suite without claiming nearby steps", () => {
	const win = "build (windows-2022, win32, x64, win, win)";
	const mac = "build (macos-26, darwin, arm64, darwin, macos)";
	const linux = "build (ubuntu-24.04, linux, x64, linux, linux)";
	const templates = "template-acceptance (ubuntu-24.04, linux-x64)";
	for (const [name, step, group, files] of [
		[mac, "Test Kitchen quit exit codes", "macos/test:unit",
			["package/src/sdks/main/__tests__/utils-quit-exit-code.test.ts"]],
		[linux, "Test host WebView delivery and RPC backpressure", "linux/test:unit",
			["package/src/shared/rpc.test.ts", "package/src/shared/windows-unicode-ui.test.ts",
				"package/src/sdks/main/core/BrowserViewHostMessageQueue.test.ts"]],
		[win, "Test cold Windows toolchain ZIP extraction", "win/test:windows-release-contract",
			["package/scripts/windows-release-validation.test.mjs"]],
		[templates, "Test template acceptance harness", "linux/test:templates",
			["scripts/accept-published-template.test.mjs"]],
	]) {
		assert.equal(groupFor(name, step), group);
		assert.equal(groupFor(name, step + " diagnostics"), null);
		assert.equal(groupFor(name === templates ? linux : templates, step), null);
		for (const file of files) {
			const tree = { revision: "local", files: new Map([[file, ""]]) };
			const prediction = analyze(tree, tree, [file]);
			const evidence = { failures: [{ group }], successfulSteps: [], runnerSeconds: 0 };
			assert.deepEqual(score(prediction, evidence, false).misses, []);
		}
	}
	assert.equal(groupFor(mac, "Test cold Windows toolchain ZIP extraction"), null);
	for (const step of ["Build Kitchen", "Typecheck Kitchen against local devkit",
		"Test Kitchen AUTO_RUN exit propagation", "Test Kitchen renderer requirements",
		"Test Kitchen result summary", "Test Kitchen artifact contracts"]) {
		assert.equal(groupFor(mac, step), null);
	}
	assert.equal(groupFor("desktop-smoke / smoke (macos-15-intel, macos-x64, x64)", "Upload screenshots and logs"), null);
});

test("only the Apple Silicon release build exercises installed Spark updates", () => {
	const step = "Exercise installed Spark update choices, relaunch and saved state";
	for (const job of ["build (macos-26, darwin, arm64, darwin, macos)", "build (macos-arm64)"]) {
		assert.equal(groupFor(job, step), "macos/spark-managed-updates");
		assert.equal(groupFor(job, step + " diagnostics"), null);
	}
	for (const job of ["build (macos-15-intel, darwin, x64, darwin, macos)", "build (macos-x64)",
		"Managed SDK and native core (macos-arm64)", "build (linux-x64)"]) assert.equal(groupFor(job, step), null);
});

test("standalone release fixtures are attributed only to their own steps and platforms", () => {
	const mac = "build (macos-15-intel, darwin, x64, darwin, macos)";
	const win = "build (windows-11-arm, win32, arm64, win, win)";
	const linux = "build (ubuntu-24.04, linux, x64, linux, linux)";
	for (const [name, step, group] of [
		[mac, "Test Rust Kitchen callback isolation", "macos/test:rust-webview-observations"],
		[win, "Test Go Kitchen callback isolation", "win/test:go-webview-observations"],
		[linux, "Test Zig Kitchen callback isolation", "linux/test:zig-webview-observations"],
		[mac, "Test packaged Bun AOT launcher and worker", "macos/bun-aot"],
		["build (macos-arm64)", "Test packaged Bun AOT launcher and worker", "macos/bun-aot"],
		[linux, "Test packaged Bun AOT launcher and worker", "linux/bun-aot"],
		["build (linux-arm64)", "Test packaged Bun AOT launcher and worker", "linux/bun-aot"],
		[win, "Test packaged Bun AOT launcher and worker", "win/bun-aot"],
		["build (windows-x64)", "Test packaged Bun AOT launcher and worker", "win/bun-aot"],
		[mac, "Test compact Spark hosts in both optimization modes", "macos/spark-compact"],
		[linux, "Test compact Spark hosts in both optimization modes", "linux/spark-compact"],
		[win, "Test compact Spark hosts in both optimization modes", "win/spark-compact"],
		[mac, "Test packaged Spark sidecars in both optimization modes", "macos/spark-sidecars"],
		[mac, "Test packaged Spark sidecars on legacy macOS tags", "macos/spark-sidecars"],
		[mac, "Test POSIX sidecar ownership with the release devkit", "macos/posix-sidecar-owner"],
		[linux, "Test POSIX sidecar ownership with the release devkit", "linux/posix-sidecar-owner"],
		[linux, "Test packaged Spark sidecars in both optimization modes", "linux/spark-sidecars"],
		[win, "Test packaged Spark sidecars in both optimization modes", "win/spark-sidecars"],
		[mac, "Verify Spark bitmap and Metal presenter pixels", "macos/spark-metal-presenters"],
		[linux, "Verify Spark native UI presenters", "linux/spark-native-presenters"],
		[win, "Verify Spark native UI presenters", "win/spark-native-presenters"],
		[linux, "Verify Spark X11 exposure recovery", "linux/spark-x11-exposure"],
		[linux, "Test portable Spark starter apps", "linux/spark-templates"],
		["build (linux-x64)", "Test portable Spark starter apps", "linux/spark-templates"],
		[linux, "Verify Linux Spark scene idle and input", "linux/spark-scene-idle"],
		["build (linux-x64)", "Verify Linux Spark scene idle and input", "linux/spark-scene-idle"],
		[linux, "Verify Linux UI frame scheduling", "linux/linux-ui-frame"],
		[linux, "Verify Linux X11 event source", "linux/linux-x11-event-source"],
		[linux, "Verify Linux X11 window resize handles", "linux/test:linux-window-resize-native"],
		[linux, "Verify Linux CEF parent lifetime", "linux/linux-cef-parent"],
		[linux, "Verify isolated Linux CEF resources and viewport output", "linux/cef-isolated"],
		[linux, "Test portable CEF find behavior", "linux/cef-find-session"],
		[win, "Test portable CEF find behavior", "win/cef-find-session"],
		[mac, "Test portable CEF find behavior", "macos/cef-find-session"],
		[linux, "Test CEF remote debugging policy", "linux/test:cef-debug"],
		[win, "Test CEF remote debugging policy", "win/test:cef-debug"],
		[mac, "Test CEF remote debugging policy", "macos/test:cef-debug"],
		[mac, "Verify macOS launch events", "macos/macos-launch-events"],
		[mac, "Verify macOS CEF resource ownership", "macos/macos-cef-resources"],
		[mac, "Verify macOS text measurement and rasterization", "macos/macos-text"],
		[mac, "Verify shared WebGPU resource ownership", "macos/wgpu-cube"],
		[win, "Verify shared WebGPU resource ownership", "win/wgpu-cube"],
		[linux, "Verify shared WebGPU resource ownership", "linux/wgpu-cube"],
		[win, "Verify Windows sessions and UI reattachment", "win/test:windows-sessions"],
		["build (windows-2025, win32, x64, win, win)", "Verify Windows sessions and UI reattachment", "win/test:windows-sessions"],
		[linux, "Test Linux runtime symbol staging", "linux/linux-release-symbols"],
		["build (ubuntu-24.04-arm, linux, arm64, linux, linux)", "Test Linux runtime symbol staging", "linux/linux-release-symbols"],
		[win, "Verify Spark socket delivery on Windows and macOS", "win/spark-sockets"],
		[linux, "Verify portable Spark SDK and projected Zig host", "linux/spark-sdk"],
		[win, "Test launcher application argument forwarding", "win/launcher-arguments"],
		[win, "Test Windows release launcher identity and full exit status", "win/test:windows-launcher-identity"],
		[win, "Test Windows release validation contract", "win/test:windows-release-contract"],
		[win, "Test Windows signing certificate lifecycle", "win/windows-signing-certificates"],
		[linux, "Test normal installer lifecycle on Linux", "linux/native-installer-lifecycle"],
		[win, "Test normal installer lifecycle on Windows", "win/native-installer-lifecycle"],
		[mac, "Test unattended installation with native release artifacts", "macos/headless-installer"],
	]) {
		assert.equal(groupFor(name, step), group);
		assert.equal(groupFor("test-vm / test:vm (macos-26)", step), null);
		assert.equal(groupFor(name, step + " diagnostics"), null);
	}
	assert.equal(groupFor("build (unknown)", "Test packaged Spark sidecars in both optimization modes"), null);
	assert.equal(groupFor(mac, "Verify Spark native UI presenters"), null);
	assert.equal(groupFor(win, "Verify Spark bitmap and Metal presenter pixels"), null);
	assert.equal(groupFor(linux, "Test Windows release validation contract"), null);
	assert.equal(groupFor(win, "Test POSIX sidecar ownership with the release devkit"), null);
	assert.equal(groupFor(win, "Test packaged Spark sidecars on legacy macOS tags"), null);
	assert.equal(groupFor(mac, "Test Windows signing certificate lifecycle"), null);
	assert.equal(groupFor(win, "Verify Spark X11 exposure recovery"), null);
	for (const job of [mac, win, "build (linux-arm64)", "build (ubuntu-24.04-arm, linux, arm64, linux, linux)"]) {
		assert.equal(groupFor(job, "Test portable Spark starter apps"), null);
		assert.equal(groupFor(job, "Verify Linux Spark scene idle and input"), null);
		assert.equal(groupFor(job, "Verify Linux X11 window resize handles"), null);
	}
	assert.equal(groupFor(win, "Verify Linux UI frame scheduling"), null);
	assert.equal(groupFor(linux, "Verify macOS CEF resource ownership"), null);
	assert.equal(groupFor(win, "Verify macOS CEF resource ownership"), null);
	assert.equal(groupFor(mac, "Verify Windows sessions and UI reattachment"), null);
	assert.equal(groupFor(linux, "Verify Windows sessions and UI reattachment"), null);
	assert.equal(groupFor(mac, "Test Linux runtime symbol staging"), null);
	assert.equal(groupFor(win, "Test Linux runtime symbol staging"), null);
	assert.equal(groupFor(linux, "Archive original Linux runtime symbols"), null);
	assert.equal(groupFor(mac, "Archive original macOS runtime symbols"), null);
	assert.equal(groupFor(linux, "Build for linux-x64"), null);
	assert.equal(groupFor(win, "Verify Windows Kitchen signatures"), null);
	assert.equal(groupFor(mac, "Test normal installer lifecycle on Windows"), null);
	assert.equal(groupFor(mac, "Build for darwin-x64"), null);
	assert.equal(groupFor(win, "Prepare pinned compilers for callback isolation tests"), null);
});

test("incomplete pages, missing attempts, invalid timestamps or mismatched jobs cannot qualify", () => {
	const j = job(1, "ui-core / macos-arm64", "Test");
	const page = { total_count: 1, jobs: [j] };
	assert.throws(() => collect(run, [{ ...page, total_count: 2 }]), /Incomplete/);
	assert.throws(() => collect(run, [{ total_count: 2, jobs: [j, j] }]), /Incomplete/);
	assert.throws(() => collect({ ...run, run_attempt: 2 }, [page]), /Incomplete/);
	assert.throws(() => collect({ ...run, head_sha: "b".repeat(40) }, [page]), /Mismatched/);
	assert.throws(() => collect(run, [{ ...page, jobs: [{ ...j, completed_at: null }] }]), /timestamps/);
});

test("only a complete green run without fallback or retry failures contributes candidate test time", () => {
	const jobs = matrix();
	const observed = collect(run, [{ total_count: jobs.length, jobs }]);
	const predictions = { fallback: [], recommendations: [{ platform: "linux", suite: "ui-core" }] };
	const result = score(predictions, observed, true);
	assert.deepEqual(result.coverageGaps, []);
	assert.equal(result.qualifying, true);
	// 6 non-Linux UI + 2 Warren steps + 3 VM + 3 architecture + 6 Kitchen.
	assert.equal(result.estimatedManualCandidateSeconds, 200);
	const callback = jobs.find(j => j.name === "build (windows-x64)");
	callback.steps.push({ ...timing, name: "Test Zig Kitchen callback isolation", conclusion: "success" });
	const evaluate = () => score(predictions, collect(run, [{ total_count: jobs.length, jobs }]), true);
	assert.equal(evaluate().estimatedManualCandidateSeconds, 200);
	callback.conclusion = callback.steps.at(-1).conclusion = "failure";
	assert.deepEqual(evaluate().misses.map(f => f.group), ["win/test:zig-webview-observations"]);
	assert.equal(evaluate().estimatedManualCandidateSeconds, 0);
	for (const blocked of [
		score({ ...predictions, fallback: ["unknown"] }, observed, true),
		score(predictions, { ...observed, failures: [{ group: "linux/ui-core" }] }, true),
		score(predictions, observed, false),
		score(predictions, { ...observed, successfulSteps: observed.successfulSteps.slice(1) }, true),
	]) {
		assert.equal(blocked.qualifying, false);
		assert.equal(blocked.estimatedManualCandidateSeconds, 0);
	}
});

test("replay uses an already-green ancestor, excludes dispatch and cancelled runs", t => {
	const cwd = mkdtempSync(join(tmpdir(), "eb-replay-"));
	t.after(() => rmSync(cwd, { recursive: true, force: true }));
	const git = (...args) => execFileSync("git", ["-c", "user.email=test@example.com", "-c", "user.name=test",
		"-c", "commit.gpgsign=false", ...args], { cwd, encoding: "utf8" }).trim();
	git("init", "-q");
	const history = [];
	for (const id of [1, 2, 3]) {
		git("commit", "--allow-empty", "-qm", String(id));
		history.push({ ...run, id, workflow_id: 3, run_number: id, event: "push", head_sha: git("rev-parse", "HEAD"),
			created_at: "2026-12-0" + id, updated_at: id === 2 ? "2026-12-04" : "2026-12-0" + id,
			path: ".github/workflows/release.yml", head_branch: "v1.0." + id, status: "completed" });
	}
	history.push({ ...history[0], id: 4, event: "workflow_dispatch" }, { ...history[0], id: 5, conclusion: "cancelled" });
	const report = replay(cwd, { workflow_runs: history.reverse() }, id => {
		const jobs = matrix().map(job => ({ ...job, run_id: id, head_sha: history.find(r => r.id === id).head_sha }));
		return [{ total_count: jobs.length, jobs }];
	});
	assert.deepEqual(report.rows.map(r => r.base), [null, 1, 1]);
	assert.equal(report.totals.compared, 2);
	assert.equal(report.totals.fallbackRuns, 2);
	assert.equal(report.excluded.length, 2);
	assert.equal(report.requiredCoverage, "full");
});

test("an equally sized replacement matrix cannot certify a baseline or manual time", () => {
	for (const [expected, before, replacement] of [
		["test:vm", "test-vm / test:vm (windows-2022)", "test-vm / test:vm (ubuntu-24.04-arm)"],
		["test:vm", "test-vm / test:vm (macos-26)", "test-vm / test:vm (macos-15-intel)"],
		["test:managed-services", "Managed SDK and native core (linux-x64)", "Managed SDK and native core (linux-native)"],
		["ui-core", "ui-core / linux-arm64", "ui-core / linux-unknown"],
		["architecture-checks", "build (windows-arm64)", "build (windows-2022, win32, x64, win, win)"],
		["spark-kitchen", "build (linux-x64)", "build (ubuntu-24.04, linux, arm64, linux, linux)"],
		["desktop-smoke", "desktop-smoke / smoke (windows-11-arm, windows-arm64, x64)",
			"desktop-smoke / smoke (windows-11-arm, windows-x64, x64)"],
		["spark-cross-bundle", "spark-cross-bundle / launch (macos-26, macos-arm64, arm64)",
			"spark-cross-bundle / launch (macos-26, macos-x64, arm64)"],
		["template-acceptance", "template-acceptance (ubuntu-24.04-arm, linux-arm64)",
			"template-acceptance (ubuntu-24.04-arm, linux-x64)"],
	]) {
		const jobs = matrix();
		jobs.find(j => j.name === before).name = replacement;
		const result = score({ recommendations: [{ platform: "linux", suite: "ui-core" }], fallback: [] },
			collect(run, [{ jobs, total_count: jobs.length }]), true);
		assert.ok(result.coverageGaps.includes(expected), replacement);
		assert.equal(result.qualifying, false);
		assert.equal(result.estimatedManualCandidateSeconds, 0);
	}
});

test("a successful UI substep cannot stand in for another step on the same architecture", () => {
	const jobs = matrix();
	const ui = jobs.find(j => j.name === "ui-core / linux-x64");
	ui.steps[0].name = ui.steps[1].name;
	const result = score({ recommendations: [], fallback: [] }, collect(run, [{ jobs, total_count: jobs.length }]), true);
	assert.deepEqual(result.coverageGaps, ["ui-core"]);
});

test("carried release jobs preserve exact target membership and reject conflicting step evidence", () => {
	const jobs = matrix();
	const carried = jobs.map(j => ({ ...j, id: j.id + 100, run_attempt: 2 }));
	const pages = [{ jobs: [...jobs, ...carried], total_count: jobs.length * 2 }];
	const evidence = collect({ ...run, run_attempt: 2 }, pages);
	assert.deepEqual(score({ recommendations: [], fallback: [] }, evidence, true).coverageGaps, []);
	assert.equal(evidence.runnerSeconds, 10 * jobs.length);
	carried[0].steps = [{ ...jobs[0].steps[0], conclusion: "failure" }];
	assert.throws(() => collect({ ...run, run_attempt: 2 }, pages), /Ambiguous/);
});
