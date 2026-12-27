// Audit native wrapper dependencies independently of the planner's source parser.
// This is evidence only. Never select jobs or waive release checks from a trace.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, readdirSync, realpathSync, writeFileSync } from "node:fs";
import { join, posix, win32 } from "node:path";
import { pathToFileURL } from "node:url";
import { linuxWrapper, macosWrapper, windowsWrapper } from "./native-wrapper-build.mjs";
import { analyzeInputs } from "./test-impact.mjs";

const stamp = "electrobun-native.json";
const wrappers = new Map([["linux", linuxWrapper], ["macos", macosWrapper], ["win", windowsWrapper]]);
const suites = ["test:vm", "architecture-checks", "wgpu-cube"];
const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8", maxBuffer: 16 << 20 });

function checkout(platform, arch, cwd) {
	if (!wrappers.has(platform) || !["x64", "arm64"].includes(arch)) throw Error("Unknown native target");
	const root = realpathSync(git(cwd, "rev-parse", "--show-toplevel").trimEnd());
	const revision = git(root, "rev-parse", "--verify", "HEAD^{commit}").trim();
	return { root, revision, platform, arch };
}

function dirtyPaths(root, revision) {
	return git(root, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", revision, "--").split("\0").filter(Boolean);
}

// Never combine depfiles left by another build, even on the same branch.
export function initializeTrace(platform, directory, arch, cwd = process.cwd()) {
	const build = checkout(platform, arch, cwd);
	mkdirSync(directory, { recursive: true });
	if (readdirSync(directory).length) throw Error("Use a fresh native trace directory");
	const dirty = dirtyPaths(build.root, build.revision);
	writeFileSync(join(directory, stamp), JSON.stringify({ ...build, dirty }), { flag: "wx" });
}

// The build emits one -MMD rule per compile, without -MP or a Make recipe.
// Only split at unescaped whitespace. Preserve escaped spaces, # and $$.
function prerequisites(text) {
	const rule = text.replace(/\\\r?\n/g, " ").trim();
	const separator = rule.indexOf(":");
	if (separator < 1 || /[\r\n]/.test(rule)) throw Error("Expected one dependency rule");
	const paths = [];
	let token = "";
	for (let i = separator + 1; i < rule.length; i++) {
		const char = rule[i];
		if (char === "\\") {
			if (++i === rule.length) throw Error("Truncated escape");
			token += rule[i];
		} else if (char === "$" && rule[i + 1] === "$") {
			token += "$";
			i++;
		} else if (/\s/.test(char)) {
			if (token) paths.push(token);
			token = "";
		} else token += char;
	}
	if (token) paths.push(token);
	if (!paths.length) throw Error("Missing source");
	return paths;
}

function msvc(text) {
	const data = JSON.parse(text.replace(/^\uFEFF/, "")).Data;
	if (!Array.isArray(data.Includes) || data.ImportedModules?.length || data.ImportedHeaderUnits?.length) {
		throw Error("Unsupported MSVC dependencies");
	}
	return [data.Source, ...data.Includes];
}

// Paths in depfiles are relative to the compiler's cwd (package). MSVC
// emits absolute paths, which may use different case from git ls-tree.
export function readTrace(bytes, { root, platform }, tracked) {
	const windows = platform === "win";
	const path = windows ? win32 : posix;
	const raw = windows ? msvc(bytes.toString("utf8")) : prerequisites(bytes.toString("utf8"));
	const inputs = new Set();
	const untracked = new Set();
	let external = 0, vendors = 0, source;
	for (const [index, name] of raw.entries()) {
		if (typeof name !== "string" || !name || name.includes("\0")) throw Error("Invalid path");
		// MSVC can use extended-length drive or UNC paths in deep checkouts.
		const normalized = windows ? name.replace(/^\\\\\?\\UNC\\/i, "\\\\").replace(/^\\\\\?\\/, "") : name;
		const absolute = path.resolve(root, "package", normalized);
		const relative = path.relative(root, absolute);
		if (path.isAbsolute(relative) || relative === ".." || relative.startsWith(".." + path.sep)) {
			external++;
			continue;
		}
		const file = relative.split(path.sep).join("/");
		const key = windows ? file.toLowerCase() : file;
		const owned = tracked.get(key);
		if (owned) {
			inputs.add(owned);
			if (index === 0) source = owned;
		} else if (key.startsWith("package/vendors/")) vendors++;
		else untracked.add(file);
	}
	if (!source) throw Error("Unknown translation unit");
	return { source, inputs: [...inputs].sort(), external, vendors, untracked: [...untracked].sort(),
		sha256: createHash("sha256").update(bytes).digest("hex") };
}

// Check each actual edge as well as suite recommendations. An unrelated
// edge can make a suite look covered while a whole include chain is missing.
function compare(report, root, inputs) {
	const { revision, reports, includes, knownWrappers } = analyzeInputs(root, report.revision, inputs);
	if (revision !== report.revision) throw Error("Revision mismatch");
	if (!knownWrappers) report.issues.push("Unresolved wrapper manifest");
	for (const unit of report.units) {
		const reached = new Set([unit.source]);
		for (const file of reached) {
			for (const dependency of includes.get(file) ?? []) reached.add(dependency);
		}
		for (const input of unit.inputs) {
			if (!reached.has(input)) report.missingEdges.push({ input, source: unit.source });
		}
	}
	for (const [input, result] of reports) {
		const selected = new Set(result.recommendations.filter(s => s.platform === report.platform).map(s => s.suite));
		const missing = suites.filter(suite => !selected.has(suite));
		if (missing.length) report.missingSuites.push({ input, missing });
		if (result.fallback.length) report.fallback.push({ input, reasons: result.fallback });
	}
}

function inspect(report, directory, root, dirtyBefore) {
	const { platform, revision } = report;
	const tracked = new Map();
	for (const file of git(root, "ls-tree", "--full-tree", "--name-only", "-rz", revision).split("\0")) {
		if (!file) continue;
		const key = platform === "win" ? file.toLowerCase() : file;
		if (tracked.has(key)) throw Error("Ambiguous repository path");
		tracked.set(key, file);
	}
	const pending = new Set(wrappers.get(platform).units.map(unit => "package/" + unit.source));
	const inputs = new Set();
	for (const entry of readdirSync(directory, { withFileTypes: true })) {
		if (entry.name === stamp) continue;
		if (!entry.isFile() || !entry.name.endsWith(platform === "win" ? ".json" : ".d")) {
			report.issues.push("Unexpected trace entry " + entry.name);
			continue;
		}
		let unit;
		try {
			unit = readTrace(readFileSync(join(directory, entry.name)), { root, platform }, tracked);
		} catch {
			report.issues.push("Unreadable or unsupported trace " + entry.name);
			continue;
		}
		if (!pending.delete(unit.source)) {
			report.issues.push("Unexpected or duplicate unit " + unit.source);
			continue;
		}
		report.units.push({ trace: entry.name, ...unit });
		if (unit.untracked.length) report.issues.push("Untracked inputs in " + unit.source);
		for (const file of unit.inputs) inputs.add(file);
	}
	for (const file of pending) report.issues.push("Missing trace for " + file);
	report.inputCount = inputs.size;
	if (!inputs.size) {
		report.issues.push("No native compiler inputs");
		return;
	}
	for (const file of new Set([...dirtyBefore, ...dirtyPaths(root, revision)])) {
		if (inputs.has(file) || file === "package/build.ts" || file === "package/scripts/native-wrapper-build.mjs" ||
			file.startsWith("package/scripts/test-impact")) report.issues.push("Changed build or audit input " + file);
	}
	compare(report, root, inputs);
}

export function auditTrace(platform, directory, arch, cwd = process.cwd()) {
	const report = { advisoryOnly: true, requiredCoverage: "full", platform, arch, revision: null,
		status: "inconclusive", suites, units: [], inputCount: 0, issues: [], missingEdges: [], missingSuites: [], fallback: [] };
	try {
		const build = checkout(platform, arch, cwd);
		report.revision = build.revision;
		const prior = JSON.parse(readFileSync(join(directory, stamp), "utf8"));
		if (!Object.keys(build).every(key => build[key] === prior[key])) {
			report.issues.push("Trace belongs to another checkout, commit or target");
			return report;
		}
		inspect(report, directory, build.root, prior.dirty);
		if (!report.issues.length) report.status = report.missingEdges.length || report.missingSuites.length ? "miss" : "matched";
	} catch (error) {
		report.issues.push("Cannot audit native inputs. " + error.message.split("\n")[0]);
	}
	return report;
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
	const [platform, directory, action] = process.argv.slice(2);
	const arch = process.env.ELECTROBUN_BUILD_ARCH || process.arch;
	if (!platform || !directory || (action && action !== "--init")) {
		throw Error("Usage: node scripts/test-impact-native.mjs <linux|macos|win> <trace-directory> [--init]");
	}
	if (action === "--init") initializeTrace(platform, directory, arch);
	else console.log(JSON.stringify(auditTrace(platform, directory, arch), null, 2));
}
