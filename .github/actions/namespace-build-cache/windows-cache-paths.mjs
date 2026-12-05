import * as fs from "node:fs";
import { resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";

const nativeFilesystem = {
	lstatSync: fs.lstatSync,
	statSync: fs.statSync,
	realpathSync: fs.realpathSync.native,
};

function requiredEnvironment(environment, name) {
	const matches = Object.entries(environment).filter(([key]) => key.toLowerCase() === name.toLowerCase());
	if (matches.length === 0 || matches.some(([, value]) => typeof value !== "string" || value.length === 0)) {
		throw new Error(`${name} must be set to a local absolute Windows path`);
	}
	const value = matches[0][1];
	if (matches.some(([, other]) => other !== value)) throw new Error(`Conflicting ${name} environment entries`);
	return value;
}

function localDrivePath(value, label, canonical = false) {
	if (typeof value !== "string" || /[\x00-\x1f\x7f]/.test(value)) throw new Error(`${label} is not a valid local Windows path`);
	// Native realpath implementations may return the extended local-drive form.
	// Never accept a caller-supplied device path, or an extended UNC path.
	if (canonical && /^\\\\\?\\[a-z]:\\/i.test(value)) value = value.slice(4);
	if (!/^[a-z]:[\\/]/i.test(value) || /[:<>"|?*]/.test(value.slice(2))) {
		throw new Error(`${label} must use an absolute local drive path`);
	}
	const parts = value.slice(3).split(/[\\/]+/).filter(Boolean);
	if (parts.some((part) => part === "." || part === ".." || /[. ]$/.test(part) ||
		/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(part))) {
		throw new Error(`${label} contains an ambiguous Windows path component`);
	}
	const normalized = win32.normalize(value);
	return normalized.length > 3 ? normalized.replace(/\\+$/, "") : normalized;
}

function samePath(left, right) {
	return left.toLowerCase() === right.toLowerCase();
}

function strictDescendant(path, parent) {
	const prefix = parent.endsWith("\\") ? parent : `${parent}\\`;
	return path.toLowerCase().startsWith(prefix.toLowerCase()) && !samePath(path, parent);
}

function assertNonOverlapping(entries, key) {
	for (let index = 0; index < entries.length; index++) {
		for (let previous = 0; previous < index; previous++) {
			const left = entries[index];
			const right = entries[previous];
			if (samePath(left[key], right[key]) || strictDescendant(left[key], right[key]) || strictDescendant(right[key], left[key])) {
				throw new Error(`Cache ${key}s overlap: ${right.name} and ${left.name}`);
			}
		}
	}
}

export function initializeWindowsCachePaths(environment = process.env) {
	const workspace = localDrivePath(requiredEnvironment(environment, "GITHUB_WORKSPACE"), "GITHUB_WORKSPACE");
	const programData = localDrivePath(requiredEnvironment(environment, "ProgramData"), "ProgramData");
	const zigGlobal = win32.join(programData, "Electrobun-CI-Cache", "zig-global");
	const paths = [
		{ name: "vendors", path: win32.join(workspace, "package", "vendors") },
		{ name: "zig-global", path: zigGlobal },
		...["core", "ui-core", "launcher", "extractor"].map((name) => ({
			name: `zig-${name}`, path: win32.join(workspace, "package", "src", name, ".zig-cache", "compiler"),
		})),
	];
	const runtimePaths = ["core", "ui-core", "launcher", "extractor"].map((name) => {
		const parent = win32.join(workspace, "package", "src", name, ".zig-cache");
		return { name: `zig-${name}-tmp`, path: win32.join(parent, "tmp"), parent };
	});
	assertNonOverlapping(paths, "path");
	assertNonOverlapping([...paths, ...runtimePaths], "path");
	// Compiler mounts intentionally sit beneath these ordinary runtime parents.
	assertNonOverlapping([...paths.slice(0, 2), ...runtimePaths.map(({ name, parent }) => ({ name, path: parent }))], "path");
	return { schema: 1, cacheRoot: null, zigGlobal, paths, runtimePaths };
}

function inspect(label, operation) {
	try {
		return operation();
	} catch (error) {
		const code = typeof error?.code === "string" && /^[A-Z0-9_]+$/.test(error.code) ? ` (${error.code})` : "";
		throw new Error(`Cannot inspect ${label}${code}`, { cause: error });
	}
}

function canonicalDirectory(filesystem, path, label) {
	const target = localDrivePath(inspect(label, () => filesystem.realpathSync(path)), label, true);
	const stat = inspect(label, () => filesystem.statSync(target));
	if (!stat.isDirectory()) throw new Error(`${label} must resolve to a directory`);
	return target;
}

function ordinaryDirectory(filesystem, path, label) {
	const stat = inspect(label, () => filesystem.lstatSync(path));
	if (stat.isSymbolicLink() || !stat.isDirectory()) throw new Error(`${label} must be an ordinary directory`);
	return canonicalDirectory(filesystem, path, label);
}

export function resolveWindowsRuntimePaths(environment = process.env, filesystem = nativeFilesystem) {
	const initialized = initializeWindowsCachePaths(environment);
	const requestedRoot = localDrivePath(requiredEnvironment(environment, "NSC_CACHE_PATH"), "NSC_CACHE_PATH");
	const cacheRoot = canonicalDirectory(filesystem, requestedRoot, "NSC_CACHE_PATH");
	const workspace = localDrivePath(requiredEnvironment(environment, "GITHUB_WORKSPACE"), "GITHUB_WORKSPACE");
	const workspaceTarget = canonicalDirectory(filesystem, workspace, "GITHUB_WORKSPACE");
	const runtimePaths = initialized.runtimePaths.map(({ name, path, parent }) => {
		const parentTarget = ordinaryDirectory(filesystem, parent, `${name} runtime parent`);
		const target = ordinaryDirectory(filesystem, path, `${name} runtime path`);
		for (const [label, value] of [["parent", parentTarget], ["path", target]]) {
			if (!strictDescendant(value, workspaceTarget)) throw new Error(`${name} runtime ${label} must be strictly inside GITHUB_WORKSPACE`);
			if (samePath(value, cacheRoot) || strictDescendant(value, cacheRoot) || strictDescendant(cacheRoot, value)) {
				throw new Error(`${name} runtime ${label} must be disjoint from NSC_CACHE_PATH`);
			}
		}
		if (!samePath(target, win32.join(parentTarget, "tmp"))) throw new Error(`${name} runtime path must resolve directly beneath its parent`);
		return { name, path, parent, target, parentTarget };
	});
	assertNonOverlapping(runtimePaths, "parentTarget");
	assertNonOverlapping(runtimePaths, "target");
	return { schema: 1, cacheRoot, paths: initialized.paths, runtimePaths };
}

export function resolveWindowsCachePaths(environment = process.env, filesystem = nativeFilesystem) {
	const runtime = resolveWindowsRuntimePaths(environment, filesystem);
	const paths = runtime.paths.map(({ name, path }) => {
		const stat = inspect(`${name} cache path`, () => filesystem.lstatSync(path));
		// Node reports NTFS junctions as symbolic links. PowerShell separately
		// verifies LinkType == Junction before changing access permissions.
		if (!stat.isSymbolicLink()) throw new Error(`${name} cache path must be a junction`);
		const target = canonicalDirectory(filesystem, path, `${name} cache target`);
		if (!strictDescendant(target, runtime.cacheRoot)) throw new Error(`${name} cache target must be strictly inside NSC_CACHE_PATH`);
		return { name, path, target };
	});
	assertNonOverlapping(paths, "target");
	return { ...runtime, paths };
}

export function runWindowsCachePaths(command, {
	environment = process.env,
	filesystem = nativeFilesystem,
	platform = process.platform,
} = {}) {
	if (platform !== "win32") throw new Error("Windows cache path commands require Windows");
	if (command === "initialize") return initializeWindowsCachePaths(environment);
	if (command === "runtime-resolve") return resolveWindowsRuntimePaths(environment, filesystem);
	if (command === "resolve") return resolveWindowsCachePaths(environment, filesystem);
	throw new Error("Usage: windows-cache-paths.mjs initialize|runtime-resolve|resolve");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	try {
		if (process.argv.length !== 3) throw new Error("Usage: windows-cache-paths.mjs initialize|runtime-resolve|resolve");
		const result = runWindowsCachePaths(process.argv[2]);
		process.stdout.write(`${JSON.stringify(result)}\n`);
	} catch (error) {
		process.stderr.write(`Windows cache paths: ${error.message}\n`);
		process.exitCode = 1;
	}
}
