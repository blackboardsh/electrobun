// Offline shadow validation. Use saved GitHub Actions API responses, including
// earlier attempts, so a successful retry can't erase evidence of a miss.
import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { plan } from "./test-impact.mjs";

// Exact step names. A build, setup, signature check, upload or unknown failure
// is never attributed to a suite just because that suite shares its job.
const mappings = [
	["Managed SDK and native core (", "test:managed-services", /^Test managed SDKs, native Insights, and lifecycle adapter$/],
	["ui-core / ", "ui-core", /^(Test|Compare native and Wasm component frames \(CPU\)|Test component input in WebKit and Chromium)$/],
	["warren / browser", "test:warren", /^Test DOM reconciliation$/],
	["warren / browser", "test:warren:browser", /^Test browser selection and interaction state$/],
	["test-vm / test:vm (", "test:vm", /^(Run Linux desktop tests|Run VM validation \(macOS and Windows desktop\))$/],
	["build (", "architecture-checks", /^Test secondary (Linux|desktop) architecture against release devkit$/],
	["build (", "spark-kitchen", /^Test Spark Kitchen with the (Linux )?release devkit$/],
	["build (", "test:native-symbol-contract", /^Test cross-platform native symbol contracts$/],
	// These standalone checks can attribute failures. They do not contribute
	// to the candidate-time estimate or change the historical baseline matrix.
	// These commands run subsets of the named local suites. In particular
	// Kitchen's quit test lives in src/sdks/main, unlike its runner tests.
	["build (", "test:unit", /^Test Kitchen quit exit codes$/],
	["build (", "test:unit", /^Test host WebView delivery and RPC backpressure$/],
	["build (", "test:windows-release-contract", /^Test cold Windows toolchain ZIP extraction$/, ["win"]],
	["template-acceptance (", "test:templates", /^Test template acceptance harness$/],
	["build (", "test:rust-webview-observations", /^Test Rust Kitchen callback isolation$/],
	["build (", "test:go-webview-observations", /^Test Go Kitchen callback isolation$/],
	["build (", "test:zig-webview-observations", /^Test Zig Kitchen callback isolation$/],
	["build (", "launcher-arguments", /^Test launcher application argument forwarding$/],
	["build (", "test:windows-launcher-identity", /^Test Windows release launcher identity and full exit status$/, ["win"]],
	["build (", "test:windows-release-contract", /^Test Windows release validation contract$/, ["win"]],
	["build (", "windows-signing-certificates", /^Test Windows signing certificate lifecycle$/, ["win"]],
	["build (", "headless-installer", /^Test unattended installation with native release artifacts$/],
	["build (", "native-installer-lifecycle", /^Test normal installer lifecycle on Linux$/, ["linux"]],
	["build (", "native-installer-lifecycle", /^Test normal installer lifecycle on Windows$/, ["win"]],
	["build (", "bun-aot", /^Test packaged Bun AOT launcher and worker$/],
	["build (", "spark-compact", /^Test compact Spark hosts in both optimization modes$/],
	["build (", "spark-sidecars", /^Test packaged Spark sidecars in both optimization modes$/],
	["build (", "spark-sidecars", /^Test packaged Spark sidecars on legacy macOS tags$/, ["macos"]],
	["build (", "posix-sidecar-owner", /^Test POSIX sidecar ownership with the release devkit$/, ["linux", "macos"]],
	["build (", "spark-sockets", /^Verify Spark socket delivery on Windows and macOS$/, ["macos", "win"]],
	["build (", "spark-bindings", /^Check the Spark API inventory$/, ["linux"]],
	["build (", "spark-sdk", /^Verify portable Spark SDK and projected Zig host$/, ["linux"]],
	["build (", "spark-metal-presenters", /^Verify Spark bitmap and Metal presenter pixels$/, ["macos"]],
	["build (", "wgpu-cube", /^Verify shared WebGPU resource ownership$/],
	["build (", "macos-text", /^Verify macOS text measurement and rasterization$/, ["macos"]],
	["build (", "spark-native-presenters", /^Verify Spark native UI presenters$/, ["linux", "win"]],
	["build (", "spark-x11-exposure", /^Verify Spark X11 exposure recovery$/, ["linux"]],
	["build (", "linux-ui-frame", /^Verify Linux UI frame scheduling$/, ["linux"]],
	["build (", "linux-x11-event-source", /^Verify Linux X11 event source$/, ["linux"]],
	["build (", "linux-cef-parent", /^Verify Linux CEF parent lifetime$/, ["linux"]],
	["build (", "cef-isolated", /^Verify isolated Linux CEF resources and viewport output$/, ["linux"]],
	["build (", "cef-find-session", /^Test portable CEF find behavior$/],
	["build (", "test:cef-debug", /^Test CEF remote debugging policy$/],
	["build (", "macos-launch-events", /^Verify macOS launch events$/, ["macos"]],
	["build (", "macos-cef-resources", /^Verify macOS CEF resource ownership$/, ["macos"]],
	["build (", "test:windows-sessions", /^Verify Windows sessions and UI reattachment$/, ["win"]],
	["build (", "test:windows-menus", /^Verify Windows menu command routing$/, ["win"]],
	["build (", "test:windows-browser-behavior", /^Verify Windows browser behavior$/, ["win"]],
	["build (", "test:windows-webview-focus", /^Verify Windows WebView focus$/, ["win"]],
	["build (", "test:windows-cef-lifecycle", /^Verify Windows CEF teardown and resources$/, ["win"]],
	["build (", "linux-release-symbols", /^Test Linux runtime symbol staging$/, ["linux"]],
	["spark-cross-bundle / launch (", "spark-cross-bundle", /^Run downloaded (Linux bundle on X11|Windows bundle on the interactive desktop|desktop bundle)$/],
	["desktop-smoke / smoke (", "desktop-smoke", /^Smoke published templates \((Linux|macOS|Windows)\)$/],
	["template-acceptance (", "template-acceptance", /^Accept published templates on (Linux|desktop)$/],
];

export function groupFor(job, step) {
	if (job === "Managed SDK and native core (linux-x64)" && step === "Test Spark shader generation and stage SPIR-V")
		return "linux/spark-shader-generation";
	// The older mixed build step also compiled and packaged the browser kit.
	// Only the standalone starter check identifies a template test failure.
	if (step === "Test portable Spark starter apps")
		return linuxX64Builds.has(job) ? "linux/spark-templates" : null;
	if (step === "Verify Linux Spark scene idle and input")
		return linuxX64Builds.has(job) ? "linux/spark-scene-idle" : null;
	if (step === "Verify Linux X11 window resize handles")
		return linuxX64Builds.has(job) ? "linux/test:linux-window-resize-native" : null;
	if (step === "Exercise installed Spark update choices, relaunch and saved state")
		return macArm64Builds.has(job) ? "macos/spark-managed-updates" : null;
	// The reusable producer has no matrix label. Only its Linux contract
	// tests count here. Compilation, packaging and transfer remain unmapped.
	if (job === "windows-core / build-core-tests" && step === "Test synchronization package contracts")
		return "linux/windows-core-fixtures";
	const platform = job === "warren / browser" ? "linux" :
		/\b(ubuntu|linux)-/.test(job) ? "linux" :
		/\bmacos-/.test(job) ? "macos" :
		/\bwindows-/.test(job) ? "win" : null;
	const match = mappings.find(([prefix, , pattern, targets]) =>
		job.startsWith(prefix) && pattern.test(step) && (!targets || targets.includes(platform)));
	return platform && match ? platform + "/" + match[1] : null;
}

function seconds(record) {
	const value = (Date.parse(record.completed_at) - Date.parse(record.started_at)) / 1000;
	if (!Number.isFinite(value) || value < 0) throw Error("Invalid timestamps: " + record.name);
	return value;
}

export function collect(run, pages) {
	const jobs = pages.flatMap(page => page.jobs);
	if (!jobs.length || !pages.every(page => page.total_count === jobs.length) ||
		new Set(jobs.map(job => job.id)).size !== jobs.length ||
		new Set(jobs.map(job => job.run_attempt)).size !== run.run_attempt) {
		throw Error("Incomplete job history for " + run.id + ". Fetch all attempts and pages.");
	}
	const seen = new Map();
	const failures = [];
	const successfulSteps = [];
	let runnerSeconds = 0;
	for (const job of jobs.sort((a, b) => b.run_attempt - a.run_attempt)) {
		if (job.run_id !== run.id || job.head_sha !== run.head_sha || job.status !== "completed" ||
			!Number.isInteger(job.run_attempt) || job.run_attempt < 1 || job.run_attempt > run.run_attempt) {
			throw Error("Mismatched job metadata for " + run.id);
		}
		if (job.conclusion === "skipped") continue;
		// GitHub can carry a prior job forward with a new job ID and the
		// same name and execution times. Count the physical execution once.
		const key = JSON.stringify([job.name, job.started_at, job.completed_at, job.conclusion]);
		const steps = JSON.stringify(job.steps.map(s => [s.name, s.started_at, s.completed_at, s.conclusion]));
		if (seen.has(key)) {
			if (seen.get(key) !== steps) throw Error("Ambiguous carried job: " + job.name);
			continue;
		}
		seen.set(key, steps);
		runnerSeconds += seconds(job);
		const record = step => ({ attempt: job.run_attempt, job: job.name, step: step?.name ?? null,
			group: step ? groupFor(job.name, step.name) : null });
		const failed = job.steps.filter(step => step.conclusion === "failure");
		for (const step of failed) failures.push(record(step));
		if (!failed.length && job.conclusion !== "success") failures.push(record(null));
		if (job.run_attempt !== run.run_attempt || job.conclusion !== "success") continue;
		for (const step of job.steps) {
			if (step.conclusion !== "success") continue;
			const entry = record(step);
			if (entry.group) successfulSteps.push({ ...entry, seconds: seconds(step) });
		}
	}
	if (run.conclusion === "failure" && !failures.length) throw Error("Missing failure for " + run.id);
	return { runnerSeconds, failures, successfulSteps };
}

// A different platform, a repeated target or a partial UI job must not
// replace a missing release check. Accept explicit target labels and the
// expanded Actions matrix tuples. An unknown layout cannot certify a base.
const coverage = new Map();
const linuxX64Builds = new Set();
const macArm64Builds = new Set();
function requireCheck(suite, step, ...jobs) {
	if (!coverage.has(suite)) coverage.set(suite, []);
	coverage.get(suite).push({ step, jobs });
}
requireCheck("test:warren", "Test DOM reconciliation", "warren / browser");
requireCheck("test:warren:browser", "Test browser selection and interaction state", "warren / browser");
for (const [runner, os, arch, platform, name, display] of [
	["ubuntu-24.04", "linux", "x64", "linux", "linux", "Linux"],
	["ubuntu-24.04-arm", "linux", "arm64", "linux", "linux", "Linux"],
	["macos-26", "macos", "arm64", "darwin", "darwin", "macOS"],
	["macos-15-intel", "macos", "x64", "darwin", "darwin", "macOS"],
	["windows-2022", "windows", "x64", "win32", "win", "Windows"],
	["windows-11-arm", "windows", "arm64", "win32", "win", "Windows"],
]) {
	const target = os + "-" + arch;
	const linux = os === "linux";
	const primary = arch === (os === "macos" ? "arm64" : "x64");
	const build = [`build (${runner}, ${platform}, ${arch}, ${name}, ${os === "windows" ? "win" : os})`, `build (${target})`];
	if (target === "macos-arm64") for (const job of build) macArm64Builds.add(job);
	if (primary) {
		requireCheck("test:managed-services", "Test managed SDKs, native Insights, and lifecycle adapter",
			`Managed SDK and native core (${target})`);
		requireCheck("test:vm", linux ? "Run Linux desktop tests" : "Run VM validation (macOS and Windows desktop)",
			`test-vm / test:vm (${runner})`);
	} else {
		requireCheck("architecture-checks", `Test secondary ${linux ? "Linux" : "desktop"} architecture against release devkit`, ...build);
	}
	if (target !== "macos-x64") {
		requireCheck("ui-core", "Test", "ui-core / " + target);
		requireCheck("ui-core", "Compare native and Wasm component frames (CPU)", "ui-core / " + target);
	}
	if (target === "linux-x64") {
		for (const job of build) linuxX64Builds.add(job);
		requireCheck("ui-core", "Test component input in WebKit and Chromium", "ui-core / " + target);
		requireCheck("test:native-symbol-contract", "Test cross-platform native symbol contracts", ...build);
	}
	requireCheck("spark-kitchen", `Test Spark Kitchen with the ${linux ? "Linux " : ""}release devkit`, ...build);
	requireCheck("spark-cross-bundle", linux ? "Run downloaded Linux bundle on X11" :
		os === "windows" ? "Run downloaded Windows bundle on the interactive desktop" : "Run downloaded desktop bundle",
		`spark-cross-bundle / launch (${runner}, ${target}, ${arch})`, `spark-cross-bundle / launch (${target})`);
	// The last smoke field names Python's architecture. Windows ARM uses x64 Python.
	const pythonArch = os === "windows" ? "x64" : arch;
	requireCheck("desktop-smoke", `Smoke published templates (${display})`,
		`desktop-smoke / smoke (${runner}, ${target}, ${pythonArch})`, `desktop-smoke / smoke (${target})`);
	requireCheck("template-acceptance", "Accept published templates on " + (linux ? "Linux" : "desktop"),
		`template-acceptance (${runner}, ${target})`, `template-acceptance (${target})`);
}

function gaps(steps) {
	const missing = [];
	for (const [suite, expected] of coverage) {
		const actual = steps.filter(s => s.group.endsWith("/" + suite));
		if (actual.length !== expected.length || expected.some(({ step, jobs }) =>
			!actual.some(s => s.step === step && jobs.includes(s.job)))) missing.push(suite);
	}
	return missing;
}

// Only these validation steps are candidates for comparing manual test costs.
// No estimated discounts on packaging, publication, smoke, signing, setup or
// failure/retry time. No release job is actually eligible for skipping.
const diagnostic = /\/(ui-core|test:warren(:browser)?|test:vm|architecture-checks|spark-kitchen)$/;
export function score(prediction, evidence, green) {
	const selected = new Set(prediction.recommendations.map(s => s.platform + "/" + s.suite));
	const misses = evidence.failures.filter(f => !selected.has(f.group));
	const coverageGaps = gaps(evidence.successfulSteps);
	const qualifying = green && !evidence.failures.length && !coverageGaps.length &&
		selected.size > 0 && !prediction.fallback.length;
	const outsideSeconds = evidence.successfulSteps.reduce((sum, step) =>
		sum + (diagnostic.test(step.group) && !selected.has(step.group) ? step.seconds : 0), 0);
	return {
		fallback: prediction.fallback,
		qualifying, coverageGaps, failures: evidence.failures, misses,
		runnerSeconds: evidence.runnerSeconds,
		estimatedManualCandidateSeconds: qualifying ? outsideSeconds : 0,
	};
}

function ancestor(cwd, base, head) {
	try {
		execFileSync("git", ["merge-base", "--is-ancestor", base, head], { cwd, stdio: "ignore" });
		return true;
	} catch {
		return false;
	}
}

export function replay(cwd, history, load) {
	const rows = [];
	const baselines = [];
	const excluded = [];
	const runs = history.workflow_runs.slice().sort((a, b) => a.run_number - b.run_number);
	if (new Set(runs.map(r => r.id)).size !== runs.length) throw Error("Repeated release run");
	for (const run of runs) {
		if (run.path !== ".github/workflows/release.yml" || run.event !== "push" ||
			!/^v\d/.test(run.head_branch) || run.status !== "completed" || !["success", "failure"].includes(run.conclusion)) {
			excluded.push(run.id);
			continue;
		}
		if (!Number.isSafeInteger(run.id) || !/^[a-f0-9]{40}$/.test(run.head_sha)) throw Error("Bad release metadata");
		const evidence = collect(run, load(run.id));
		// Never use a future green run or a tag from another branch.
		const base = baselines.find(b => Date.parse(b.updated_at) <= Date.parse(run.created_at) &&
			b.workflow_id === run.workflow_id && ancestor(cwd, b.head_sha, run.head_sha));
		const green = run.conclusion === "success";
		const prediction = base ? plan(cwd, base.head_sha, run.head_sha) :
			{ recommendations: [], fallback: ["No prior successful ancestor with completed release coverage"] };
		rows.push({ run: run.id, base: base?.id ?? null, head: run.head_sha, conclusion: run.conclusion,
			...score(prediction, evidence, green) });
		if (green && !gaps(evidence.successfulSteps).length) baselines.unshift(run);
	}
	const compared = rows.filter(row => row.base);
	const sum = fn => compared.reduce((n, r) => n + fn(r), 0);
	return {
		advisoryOnly: true, requiredCoverage: "full", excluded, rows,
		totals: {
			compared: compared.length,
			fallbackRuns: sum(r => Number(r.fallback.length > 0)),
			qualifyingRuns: sum(r => Number(r.qualifying)),
			failedStepsOrJobs: sum(r => r.failures.length),
			misses: sum(r => r.misses.length),
			unmappedFailures: sum(r => r.failures.filter(f => f.group === null).length),
			runnerSeconds: sum(r => r.runnerSeconds),
			estimatedManualCandidateSeconds: sum(r => r.estimatedManualCandidateSeconds),
		},
	};
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
	const folder = process.argv[2];
	if (!folder) throw Error("Usage: node test-impact-replay.mjs <saved-run-directory>");
	const read = file => JSON.parse(readFileSync(join(folder, file), "utf8"));
	console.log(JSON.stringify(replay(process.cwd(), read("runs.json"), id => read(id + ".json")), null, 2));
}
