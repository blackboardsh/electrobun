// Preserve predictions made by the planner at the time of a release. Offline,
// advisory only. Never run a planner or a checkout from the saved reports.
import { createHash } from "node:crypto";
import { readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { collect, score } from "./test-impact-replay.mjs";

const digest = value => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const sha = value => typeof value === "string" && /^[0-9a-f]{40}$/.test(value);
const positive = n => Number.isSafeInteger(n) && n > 0;
function time(value) {
	if (typeof value !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z$/.test(value) ||
		!Number.isFinite(Date.parse(value)) || new Date(value).toISOString().slice(0, 19) !== value.slice(0, 19)) {
		throw Error("Expected a UTC timestamp, got " + value);
	}
	return Date.parse(value);
}

// Preserve the explanation without copying filenames or raw errors into history.
function fallbackKind(reason, paths) {
	if (!reason) return null;
	if (reason.startsWith("Empty or large diff.")) {
		if (paths === null) return "empty-or-large-diff";
		return paths ? "large-diff" : "empty-diff";
	}
	if (reason.startsWith("Unknown, build or policy input: ")) return "unknown-or-policy";
	if (reason.startsWith("No mapped suite: ")) return "unmapped";
	if (reason.startsWith("Fixture-only coverage: ")) return "fixture-only";
	if (reason.startsWith("Public ABI input: ")) return "abi";
	if (reason.startsWith("Native entry point or exports: ")) return "native-entry";
	if (reason.includes("No advisory evidence.")) return "analysis-limit";
	return "other";
}

function frozen(run, read, prior) {
	const report = read(run.id + ".impact.json");
	const meta = read(run.id + ".impact-meta.json");
	if (!report) {
		if (meta) throw Error("Missing original prediction for " + run.id);
		return prior ?? null;
	}
	if (Object.hasOwn(report, "comparison") || report.advisoryOnly !== true || report.requiredCoverage !== "full" || !sha(report.base) ||
		report.head !== run.head_sha || !Array.isArray(report.fallback) ||
		!report.fallback.every(reason => typeof reason === "string" && reason) ||
		!Array.isArray(report.recommendations) || !report.recommendations.every(r =>
			["linux", "macos", "win"].includes(r?.platform) && typeof r.suite === "string" && r.suite &&
			(r.revision === undefined || [report.base, report.head].includes(r.revision)))) {
		throw Error("Invalid prediction or wrong head for " + run.id);
	}
	if (meta) time(meta.capturedAt);
	if (meta?.attempt !== undefined && (!positive(meta.attempt) || meta.attempt > run.run_attempt)) {
		throw Error("Invalid prediction attempt for " + run.id);
	}
	const hash = digest(report);
	if (prior && (prior.hash !== hash || (prior.capturedAt && meta &&
		(prior.capturedAt !== meta.capturedAt || prior.attempt !== (meta.attempt ?? null))))) {
		throw Error("Conflicting frozen prediction for " + run.id);
	}
	const count = prefix => report.fallback.filter(reason => reason.startsWith(prefix)).length;
	const changedPaths = Array.isArray(report.changed) ? report.changed.length : null;
	return {
		hash, base: report.base, capturedAt: meta?.capturedAt ?? prior?.capturedAt ?? null,
		attempt: meta?.attempt ?? prior?.attempt ?? null,
		groups: [...new Set(report.recommendations.map(r => r.platform + "/" + r.suite))].sort(),
		changedPaths, firstFallback: fallbackKind(report.fallback[0], changedPaths),
		fallbackReasons: report.fallback.length, unmappedInputs: count("No mapped suite: "),
		fixtureOnlyInputs: count("Fixture-only coverage: "), unknownOrPolicyInputs: count("Unknown, build or policy input: "),
	};
}

function timingOf(prediction, start, cutoff, end) {
	if (!prediction) return "missing";
	if (!prediction.capturedAt) return "undated";
	const captured = time(prediction.capturedAt);
	if (captured >= end) return "retrospective";
	if (prediction.attempt > 1 || captured >= cutoff) return "late-in-run";
	return captured < start ? "pre-start" : "during";
}

function summarizeRun(run, pages, prediction, prior) {
	const evidence = collect(run, pages);
	const { coverageGaps } = score({ recommendations: [], fallback: [] }, evidence, false);
	const start = time(run.created_at);
	const end = time(run.updated_at);
	if (prior && (prior.head !== run.head_sha || prior.workflow !== run.workflow_id ||
		prior.tag !== run.head_branch || prior.createdAt !== run.created_at || end < time(prior.updatedAt) ||
		prior.attempts.length > run.run_attempt || (prior.attempts.length === run.run_attempt && prior.conclusion !== run.conclusion))) {
		throw Error("Stale or mismatched history for " + run.id);
	}

	// collect attributes carried jobs to their last appearance for coverage.
	// Attribute their work and any failures to the first physical execution.
	const seen = new Map();
	const owner = new Map();
	const attempts = Array.from({ length: run.run_attempt }, () => ({ jobs: 0, runnerSeconds: 0, failures: [], records: [] }));
	let firstEnd = start, lastEnd = start, firstFailure = Infinity;
	const jobs = pages.flatMap(page => page.jobs).sort((a, b) => a.run_attempt - b.run_attempt || a.id - b.id);
	for (const job of jobs) {
		if (!positive(job.id)) throw Error("Invalid job ID in " + run.id);
		const attempt = attempts[job.run_attempt - 1];
		const key = JSON.stringify([job.name, job.started_at, job.completed_at, job.conclusion]);
		const steps = digest(job.steps?.map(s => [s.name, s.started_at, s.completed_at, s.conclusion]) ?? []);
		attempt.records.push([job.id, key, steps]);
		if (job.conclusion === "skipped") continue;
		const slot = job.run_attempt + "/" + job.name;
		const copy = seen.get(key);
		if (owner.has(slot) || (copy && copy.steps !== steps)) throw Error("Ambiguous repeated job in " + run.id);
		owner.set(slot, copy?.attempt ?? job.run_attempt);
		if (copy) continue;
		seen.set(key, { attempt: job.run_attempt, steps });
		const begin = time(job.started_at), finish = time(job.completed_at);
		if (begin < start || finish > end) throw Error("Job outside run " + run.id);
		attempt.jobs++;
		attempt.runnerSeconds += (finish - begin) / 1000;
		if (job.run_attempt === 1) firstEnd = Math.max(firstEnd, finish);
		lastEnd = Math.max(lastEnd, finish);
		// Stop before a failing step starts, since logs can expose its outcome
		// before GitHub records the step's end. Fall back to the job start.
		const failed = job.steps.filter(step => step.conclusion === "failure");
		if (!failed.length && job.conclusion !== "success") firstFailure = Math.min(firstFailure, begin);
		for (const step of failed) {
			const at = time(step.started_at ?? job.started_at);
			const done = time(step.completed_at ?? job.completed_at);
			if (at < begin || at > done || done > finish) throw Error("Failed step outside job in " + run.id);
			firstFailure = Math.min(firstFailure, at);
		}
	}
	if (!attempts[0].jobs) throw Error("Empty initial attempt for " + run.id);
	for (const { job, step, group, attempt } of evidence.failures) {
		attempts[owner.get(attempt + "/" + job) - 1].failures.push({ job, step, group });
	}
	const cutoff = Math.min(firstEnd, firstFailure);
	return {
		run: run.id, workflow: run.workflow_id, tag: run.head_branch, head: run.head_sha,
		createdAt: run.created_at, updatedAt: run.updated_at, conclusion: run.conclusion,
		elapsedSeconds: (lastEnd - start) / 1000, runnerSeconds: evidence.runnerSeconds,
		// Only a new attempt can clear gaps. A stricter matrix can uncover more.
		coverageGaps: prior?.attempts.length === run.run_attempt
			? [...new Set([...prior.coverageGaps, ...coverageGaps])] : coverageGaps,
		prediction, timing: timingOf(prediction, start, cutoff, lastEnd), cutoff: new Date(cutoff).toISOString(),
		attempts: attempts.map(({ records, ...summary }, i) => {
			const hash = digest(records);
			const old = prior?.attempts[i];
			if (old && old.hash !== hash) throw Error("Changed earlier attempt in " + run.id);
			// Preserve failure attribution even when later step mappings improve.
			return old ?? { ...summary, hash };
		}),
	};
}

export function history(runs, read, prior) {
	if (prior && (prior.version !== 1 || prior.advisoryOnly !== true || prior.requiredCoverage !== "full" ||
		!Array.isArray(prior.rows))) throw Error("Invalid prior history");
	const rows = new Map(structuredClone(prior?.rows ?? []).map(row => [row.run, row]));
	if (rows.size !== (prior?.rows.length ?? 0)) throw Error("Repeated prior release run");
	if (prior?.excluded?.some(id => rows.has(id))) throw Error("Conflicting exclusion in prior release history");
	const seen = new Set();
	const excluded = [];
	for (const run of runs.workflow_runs) {
		if (!positive(run.id) || seen.has(run.id)) throw Error("Invalid or repeated release ID");
		seen.add(run.id);
		if (run.path !== ".github/workflows/release.yml" || run.event !== "push" ||
			!/^v\d/.test(run.head_branch) || run.status !== "completed" || !["success", "failure"].includes(run.conclusion)) {
			// A cancelled or pending retry supersedes the earlier outcome for
			// this ID. Never offer that stale outcome to later forecasts.
			if (rows.has(run.id)) throw Error("Conflicting release snapshot for " + run.id);
			excluded.push(run.id);
			continue;
		}
		if (!positive(run.workflow_id) || !sha(run.head_sha) || !positive(run.run_attempt)) throw Error("Bad release " + run.id);
		const priorRow = rows.get(run.id);
		const prediction = frozen(run, read, priorRow?.prediction);
		rows.set(run.id, summarizeRun(run, read(run.id + ".json"), prediction, priorRow));
	}
	const ordered = [...rows.values()].sort((a, b) => time(a.createdAt) - time(b.createdAt) || a.run - b.run);
	const totals = {
		runs: rows.size, attempts: 0, runnerSeconds: 0, retryRunnerSeconds: 0, timing: {},
		fallbackRuns: 0, zeroGroupForecasts: 0, zeroGroupMisses: 0,
		unmappedInputs: 0, fixtureOnlyInputs: 0, unknownOrPolicyInputs: 0,
		failures: 0, unmappedFailures: 0, scoredRuns: 0, scoredFailures: 0, unscoredFailures: 0, predictedFailures: 0, misses: 0,
	};
	const green = new Map();
	for (const row of ordered) {
		const p = row.prediction;
		totals.attempts += row.attempts.length;
		totals.runnerSeconds += row.runnerSeconds;
		totals.retryRunnerSeconds += row.runnerSeconds - row.attempts[0].runnerSeconds;
		totals.timing[row.timing] = (totals.timing[row.timing] ?? 0) + 1;
		if (p) {
			// Older v1 rows contain the group list but omit the path diagnostics.
			p.changedPaths ??= null;
			p.firstFallback ??= null;
			if (p.fallbackReasons) totals.fallbackRuns++;
			if (!p.groups.length) totals.zeroGroupForecasts++;
		}
		for (const key of ["unmappedInputs", "fixtureOnlyInputs", "unknownOrPolicyInputs"]) totals[key] += p?.[key] ?? 0;
		const base = p && green.get(row.workflow + "/" + p.base);
		row.baseline = base && time(base.updatedAt) <= Math.min(time(row.createdAt), p.capturedAt ? time(p.capturedAt) : Infinity)
			? base.run : null;
		// A real failure still tests a forecast when it stops a release early.
		// An incomplete green matrix provides no evidence of a correct prediction.
		const observed = !row.coverageGaps.length || row.attempts.some(a => a.failures.length);
		row.scored = !!row.baseline && observed && ["pre-start", "during"].includes(row.timing);
		if (row.scored) totals.scoredRuns++;
		for (const attempt of row.attempts) for (const failure of attempt.failures) {
			totals.failures++;
			if (!failure.group) totals.unmappedFailures++;
			failure.predicted = row.scored ? p.groups.includes(failure.group) : null;
			if (row.scored) {
				totals.scoredFailures++;
				if (failure.predicted) totals.predictedFailures++;
				else {
					totals.misses++;
					if (!p.groups.length) totals.zeroGroupMisses++;
				}
			} else totals.unscoredFailures++;
		}
		const key = row.workflow + "/" + row.head;
		if (row.conclusion === "success" && !row.coverageGaps.length &&
			(!green.has(key) || time(row.updatedAt) < time(green.get(key).updatedAt))) green.set(key, row);
	}
	return { version: 1, advisoryOnly: true, requiredCoverage: "full", excluded, totals, rows: ordered };
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
	const [, , folder, previous] = process.argv;
	if (!folder) throw Error("Usage: node test-impact-history.mjs <saved-run-directory> [prior-history.json]");
	const parse = path => JSON.parse(readFileSync(path, "utf8"));
	function read(name) {
		try { return parse(join(folder, name)); }
		catch (error) {
			if (error.code === "ENOENT" && name.includes(".impact")) return null;
			throw error;
		}
	}
	console.log(JSON.stringify(history(read("runs.json"), read, previous ? parse(previous) : null), null, 2));
}
