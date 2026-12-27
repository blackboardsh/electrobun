import assert from "node:assert/strict";
import test from "node:test";
import { history } from "./test-impact-history.mjs";
import { analyze } from "./test-impact.mjs";

const at = n => new Date(Date.UTC(2026, 11, 27, 0, 0, n)).toISOString();
const base = {
	id: 1, head_sha: "a".repeat(40), status: "completed", conclusion: "success",
	head_branch: "v1", path: ".github/workflows/release.yml", workflow_id: 42, event: "push",
	run_attempt: 1, created_at: at(0), updated_at: at(20),
};
const run = { ...base, id: 2, head_sha: "b".repeat(40), head_branch: "v2", run_attempt: 2,
	created_at: at(60), updated_at: at(121) };
const step = (name, start, end, conclusion = "success") =>
	({ name, started_at: at(start), completed_at: at(end), conclusion });
function job(r, id, name, start, end, steps, attempt = 1) {
	return { ...step(name, start, end), id, status: "completed", run_attempt: attempt,
		run_id: r.id, head_sha: r.head_sha, steps };
}
const page = jobs => [{ total_count: jobs.length, jobs }];

// Exercise the release coverage guard with the same job groups as the replay.
function baseline() {
	const jobs = [];
	const add = (name, ...steps) => jobs.push(job(base, 100 + jobs.length, name, 1, 10,
		steps.map(name => step(name, 2, 9))));
	add("warren / browser", "Test DOM reconciliation", "Test browser selection and interaction state");
	for (const [os, primary, vm, smoke, bundle] of [
		["windows", "x64", "windows-2022", "Windows", "Windows bundle on the interactive desktop"],
		["linux", "x64", "ubuntu-24.04", "Linux", "Linux bundle on X11"],
		["macos", "arm64", "macos-26", "macOS", "desktop bundle"],
	]) {
		add("Managed SDK and native core (" + os + "-" + primary + ")", "Test managed SDKs, native Insights, and lifecycle adapter");
		add("test-vm / test:vm (" + vm + ")", os === "linux" ? "Run Linux desktop tests" : "Run VM validation (macOS and Windows desktop)");
		for (const arch of ["x64", "arm64"]) {
			const target = os + "-" + arch;
			if (target !== "macos-x64") {
				const ui = ["Test", "Compare native and Wasm component frames (CPU)"];
				if (target === "linux-x64") ui.push("Test component input in WebKit and Chromium");
				add("ui-core / " + target, ...ui);
			}
			const steps = [os === "linux" ? "Test Spark Kitchen with the Linux release devkit" : "Test Spark Kitchen with the release devkit"];
			if (target === "linux-x64") steps.push("Test cross-platform native symbol contracts");
			if (arch !== primary) steps.push("Test secondary " + (os === "linux" ? "Linux" : "desktop") + " architecture against release devkit");
			add("build (" + target + ")", ...steps);
			add("spark-cross-bundle / launch (" + target + ")", "Run downloaded " + bundle);
			add("desktop-smoke / smoke (" + target + ")", "Smoke published templates (" + smoke + ")");
			add("template-acceptance (" + target + ")", "Accept published templates on " + (os === "linux" ? "Linux" : "desktop"));
		}
	}
	return page(jobs);
}

function snapshot() {
	const failed = { ...job(run, 1, "ui-core / linux-x64", 70, 80,
		[step("Test", 75, 77, "failure"), step("Upload", 77, 79, "failure")]), conclusion: "failure" };
	const success = job(run, 2, "ui-core / macos-arm64", 65, 90, [step("Test", 70, 80)]);
	const retry = job(run, 4, failed.name, 110, 120, [step("Test", 111, 119)], 2);
	const files = {
		"1.json": baseline(),
		"2.json": page([failed, success, { ...success, id: 3, run_attempt: 2 }, retry]),
		"2.impact.json": {
			base: base.head_sha, head: run.head_sha, advisoryOnly: true, requiredCoverage: "full",
			recommendations: [{ platform: "linux", suite: "ui-core", revision: base.head_sha }],
			fallback: ["Unknown, build or policy input: package/build.ts", "No mapped suite: x", "Fixture-only coverage: y"],
		},
		"2.impact-meta.json": { capturedAt: at(65) },
	};
	const read = name => files[name];
	const pull = (list = [run, base], prior) => history({ workflow_runs: list }, read, prior);
	return { files, jobs: files["2.json"][0].jobs, pull };
}

test("scores the original prediction even on fallback and counts physical work once", () => {
	const { pull } = snapshot();
	const result = pull();
	const row = result.rows[1];
	assert.equal(result.requiredCoverage, "full");
	assert.equal(result.advisoryOnly, true);
	assert.equal(row.baseline, base.id);
	assert.equal(row.prediction.firstFallback, "unknown-or-policy");
	assert.equal(row.timing, "during");
	assert.equal(row.cutoff, at(75));
	assert.equal(row.elapsedSeconds, 60);
	assert.equal(row.runnerSeconds, 45);
	assert.deepEqual(row.attempts.map(a => a.jobs), [2, 1]);
	assert.deepEqual(row.attempts[0].failures.map(f => [f.group, f.predicted]), [["linux/ui-core", true], [null, false]]);
	assert.deepEqual(result.totals, {
		runs: 2, attempts: 3, runnerSeconds: result.rows[0].runnerSeconds + 45, retryRunnerSeconds: 10,
		timing: { missing: 1, during: 1 }, fallbackRuns: 1, zeroGroupForecasts: 0, zeroGroupMisses: 0,
		unmappedInputs: 1, fixtureOnlyInputs: 1,
		unknownOrPolicyInputs: 1, failures: 2, unmappedFailures: 1, scoredRuns: 1,
		scoredFailures: 2, unscoredFailures: 0, predictedFailures: 1, misses: 1,
	});
});

test("a beta.58-sized release forecasts Core checks without erasing the original Windows ARM miss", () => {
	const { files, pull } = snapshot();
	const login = "package/src/core/login_windows.zig";
	const common = Array.from({ length: 518 }, (_, i) => "templates/fixture/module-" + i + ".ts");
	const changed = [...common, login];
	const fallback = ["Empty or large diff. Retain full coverage."];
	const failed = { ...run, run_attempt: 1, conclusion: "failure" };
	const check = job(failed, 1, "build (windows-11-arm, win32, arm64, win, win)", 70, 80,
		[step("Test secondary desktop architecture against release devkit", 75, 79, "failure")]);
	files["2.json"] = page([{ ...check, conclusion: "failure" }]);
	files["2.impact.json"] = { ...files["2.impact.json"], changed, fallback, recommendations: [] };
	const original = pull([base, failed]);
	const row = original.rows[1];
	assert.equal(row.prediction.changedPaths, 519);
	assert.equal(row.prediction.firstFallback, "large-diff");
	assert.equal(original.totals.zeroGroupForecasts, 1);
	assert.equal(original.totals.zeroGroupMisses, 1);
	assert.equal(original.totals.misses, 1);
	assert.equal(row.attempts[0].failures[0].group, "win/architecture-checks");
	assert.equal(row.attempts[0].failures[0].predicted, false);

	// Only the last input should reach Core, beyond the old 500-path cutoff.
	const before = { revision: base.head_sha, files: new Map(common.map(f => [f, ""])) };
	const after = { revision: run.head_sha, files: new Map(before.files).set(login, "test { }") };
	const revised = analyze(before, after, changed);
	assert.equal(revised.advisoryOnly, true);
	assert.equal(revised.requiredCoverage, "full");
	assert.deepEqual(revised.fallback, fallback);
	for (const suite of ["architecture-checks", "test:core-synchronization"]) {
		const groups = revised.recommendations.filter(r => r.suite === suite);
		assert.deepEqual(groups.map(r => r.platform), ["linux", "macos", "win"]);
		for (const group of groups) assert.deepEqual(group.chain, [login]);
	}
	files["2.impact.json"] = revised;
	assert.throws(() => pull([failed], original), /Conflicting frozen prediction/);
});

test("version 1 summaries distinguish missing forecasts from reports with zero groups", () => {
	const { files, pull } = snapshot();
	files["2.impact.json"].recommendations = [];
	const original = pull();
	const prior = structuredClone(original);
	delete prior.rows[1].prediction.changedPaths;
	delete prior.rows[1].prediction.firstFallback;
	delete prior.totals.zeroGroupForecasts;
	delete prior.totals.zeroGroupMisses;
	const retained = pull([], prior);
	assert.equal(retained.rows[1].prediction.changedPaths, null);
	assert.equal(retained.rows[1].prediction.firstFallback, null);
	assert.equal(retained.totals.zeroGroupForecasts, 1);
	assert.equal(retained.totals.zeroGroupMisses, 2);
	assert.deepEqual(pull([run], retained), original);
	files["2.impact-meta.json"].capturedAt = at(122);
	const late = pull();
	assert.equal(late.totals.zeroGroupForecasts, 1);
	assert.equal(late.totals.zeroGroupMisses, 0);
});

test("only predictions preceding the first failing step and original completion get credit", () => {
	for (const [capture, timing, scored] of [
		[50, "pre-start", true], [60, "during", true], [74, "during", true], [75, "late-in-run", false],
		[79, "late-in-run", false], [112, "late-in-run", false], [120, "retrospective", false],
		[null, "undated", false], [undefined, "missing", false],
	]) {
		const { files, pull } = snapshot();
		if (capture == null) delete files["2.impact-meta.json"];
		else files["2.impact-meta.json"] = { capturedAt: at(capture), attempt: 1 };
		if (capture === undefined) delete files["2.impact.json"];
		const result = pull();
		assert.equal(result.rows[1].timing, timing);
		assert.equal(result.rows[1].scored, scored);
		assert.equal(result.totals.unscoredFailures, scored ? 0 : 2);
		assert.equal(result.totals.predictedFailures, scored ? 1 : 0);
	}
	const { jobs, files, pull } = snapshot();
	files["2.impact-meta.json"].attempt = 2;
	assert.equal(pull().totals.scoredRuns, 0);
	jobs[0].steps = [];
	files["2.impact-meta.json"] = { capturedAt: at(70) };
	assert.equal(pull().totals.unscoredFailures, 1);
	jobs[0].conclusion = "success";
	files["2.impact-meta.json"] = { capturedAt: at(90) };
	assert.equal(pull().rows[1].timing, "late-in-run");
	files["2.impact-meta.json"] = { capturedAt: at(50) };
	assert.equal(pull().totals.scoredRuns, 0, "incomplete green coverage cannot validate a forecast");
});

test("requires the reported base to have completed matching release coverage before prediction", () => {
	const { pull, files } = snapshot();
	for (const changed of [{ workflow_id: 77 }, { updated_at: at(62) }]) {
		assert.equal(pull([{ ...base, ...changed }, run]).totals.scoredRuns, 0);
	}
	assert.equal(pull([run]).totals.scoredRuns, 0);
	files["2.impact-meta.json"].capturedAt = at(19);
	assert.equal(pull().totals.scoredRuns, 0);
	files["2.impact-meta.json"].capturedAt = at(50);
	files["1.json"] = page(files["1.json"][0].jobs.slice(1));
	assert.equal(pull().totals.scoredRuns, 0);
	assert.deepEqual(pull([{ ...run, event: "workflow_dispatch" }, { ...base, conclusion: "cancelled" }]).excluded, [2, 1]);
});

test("a cancelled or pending retry cannot leave the previous green run eligible as a baseline", () => {
	const { pull } = snapshot();
	const prior = pull([base]);
	for (const [status, conclusion] of [["completed", "cancelled"], ["in_progress", null], ["queued", null]]) {
		const retry = { ...base, run_attempt: 2, status, conclusion, updated_at: at(42) };
		assert.throws(() => pull([retry, run], prior), /Conflicting/);
		assert.throws(() => pull([run, retry], prior), /Conflicting/);
	}
	// Detect stale summaries from a previous collector that retained the
	// green row while listing the very same run as excluded.
	assert.throws(() => pull([run], { ...prior, excluded: [base.id] }), /Conflicting/);
	assert.deepEqual(prior, pull([base]));
});

test("a stale update timestamp cannot make the baseline eligible retroactively", () => {
	const { files, pull } = snapshot();
	files["2.impact-meta.json"].capturedAt = at(60);
	const original = pull();
	assert.equal(original.totals.scoredRuns, 1);
	// Re-evaluate dependent rows even if the refresh only mentions the base.
	const newer = pull([{ ...base, updated_at: at(62) }], original);
	assert.equal(newer.rows[1].baseline, null);
	assert.equal(newer.totals.scoredRuns, 0);
	assert.equal(newer.totals.unscoredFailures, 2);
	assert.throws(() => pull([base, run], newer), /Stale/);
	const precise = pull([{ ...base, updated_at: at(62).replace(".000Z", ".001Z") }], newer);
	assert.throws(() => pull([{ ...base, updated_at: at(62) }], precise), /Stale/);
	assert.equal(pull([{ ...base, updated_at: at(62).replace(".000Z", "Z") }], newer).totals.scoredRuns, 0);
});

test("a refresh cannot reuse a stale green matrix or forget previously observed gaps", () => {
	const { files, pull } = snapshot();
	const earlier = pull();
	earlier.rows[0].coverageGaps = ["previously-missing-check"];
	assert.equal(pull([base], earlier).totals.scoredRuns, 0);
	files["1.json"] = page(files["1.json"][0].jobs.slice(1));
	const stale = pull();
	stale.rows[0].coverageGaps = [];
	assert.equal(pull([base], stale).totals.scoredRuns, 0);
});

test("a failed step finishing before it starts cannot provide a prediction cutoff", () => {
	const { jobs, pull } = snapshot();
	jobs[0].steps[0].started_at = at(78);
	assert.throws(() => pull(), /Failed step outside job/);
});

test("new pulls extend a failed run without losing its head, forecast, first miss or timing", () => {
	const saved = snapshot();
	const first = { ...run, conclusion: "failure", run_attempt: 1, updated_at: at(91) };
	saved.files["2.json"] = page(saved.jobs.slice(0, 2));
	const prior = saved.pull([first, base]);
	const original = structuredClone(prior);
	const { files, pull, jobs } = snapshot();
	delete files["2.impact.json"];
	delete files["2.impact-meta.json"];
	const updated = pull([run], prior);
	assert.deepEqual(updated, snapshot().pull());
	assert.deepEqual(prior, original);
	assert.deepEqual(pull([run], updated), updated);
	assert.throws(() => saved.pull([first], updated), /Stale/);
	jobs[0].steps[0].name = "Rewritten history";
	assert.throws(() => pull([run], updated), /Changed earlier attempt/);
});

test("a failure carried forward under a new ID remains a single first-attempt miss", () => {
	const { pull, jobs } = snapshot();
	jobs[2] = { ...jobs[0], id: 3, run_attempt: 2 };
	jobs[3].name = jobs[1].name;
	const record = pull([{ ...run, conclusion: "failure" }, base]);
	assert.equal(record.totals.failures, 2);
	assert.equal(record.totals.misses, 1);
	assert.deepEqual(record.rows[1].attempts.map(a => a.failures.length), [2, 0]);
	jobs[2].steps = [step("Other", 75, 77, "failure")];
	assert.throws(() => pull(), /Ambiguous/);
});

test("rejects changed forecasts, wrong commits, incomplete pages and outcome-aware inputs", () => {
	const { files, pull } = snapshot();
	const prior = pull();
	const report = files["2.impact.json"];
	for (const patch of [{ head: base.head_sha }, { comparison: {} }, { requiredCoverage: "none" },
		{ recommendations: [{ platform: "win", suite: "ui-core", revision: "e".repeat(40) }] }]) {
		files["2.impact.json"] = { ...report, ...patch };
		assert.throws(() => pull(), /Invalid prediction/);
	}
	files["2.impact.json"] = { ...report, fallback: [] };
	assert.throws(() => pull([run], prior), /Conflicting/);
	files["2.impact.json"] = report;
	files["2.impact-meta.json"].capturedAt = at(121);
	assert.throws(() => pull([run], prior), /Conflicting/);
	files["2.impact-meta.json"] = { capturedAt: "2026-02-30T00:00:00Z" };
	assert.throws(() => pull(), /UTC timestamp/);
	files["2.impact-meta.json"] = { capturedAt: at(65), attempt: 3 };
	assert.throws(() => pull(), /Invalid prediction attempt/);
	delete files["2.impact-meta.json"];
	assert.throws(() => pull([run, run]), /repeated release/);
	files["2.json"][0].total_count++;
	assert.throws(() => pull(), /Incomplete job history/);
});
