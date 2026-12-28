import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { forecast } from "./test-impact-forecast.mjs";

test("forecast uses a prior successful release on the tested line, across skipped and unrelated tags", t => {
	const cwd = mkdtempSync(join(tmpdir(), "eb-forecast-"));
	t.after(() => rmSync(cwd, { recursive: true, force: true }));
	const git = (...args) => execFileSync("git", ["-c", "user.name=Fixture", "-c", "user.email=eb@example.invalid",
		"-c", "commit.gpgSign=false", ...args], { cwd, encoding: "utf8" }).trim();
	git("init", "-q");
	const commit = name => {
		writeFileSync(join(cwd, name), "throw Error('never execute these trees')");
		git("add", name);
		git("commit", "-qm", name);
		return git("rev-parse", "HEAD");
	};
	const old = commit("old.js");
	const base = commit("base.js");
	const failed = commit("failed.js");
	const head = commit("head.js");
	git("checkout", "-q", "--detach", old);
	const other = commit("other.js");
	const record = (run_number, head_sha, extra) => ({
		path: ".github/workflows/release.yml", event: "push", status: "completed", conclusion: "success",
		head_branch: "v2.0.9-beta." + run_number, head_sha, run_number, ...extra,
	});
	const ineligible = [
		record(3, failed, { conclusion: "failure" }), record(4, failed, { event: "workflow_dispatch" }),
		record(5, other), record(6, failed, { head_branch: "main" }), record(7, failed, { path: "tests" }),
		record(8, failed, { status: "in_progress" }), record(9, head), record(10, "--help"),
	];
	const runs = { workflow_runs: [record(1, old), ...ineligible, record(2, base)] };
	const report = forecast(cwd, runs, head);
	assert.equal(report.base, base);
	assert.equal(report.head, head);
	assert.equal(report.requiredCoverage, "full");
	assert.equal(report.advisoryOnly, true);
	assert.deepEqual(report.changed, ["failed.js", "head.js"]);
	assert.equal(forecast(cwd, { workflow_runs: ineligible }, head), null);
	runs.workflow_runs.push(record(11, "1".repeat(40)));
	assert.equal(forecast(cwd, runs, head), null);
	assert.throws(() => forecast(cwd, runs, "HEAD"));
	assert.throws(() => forecast(cwd, {}, head));
});
