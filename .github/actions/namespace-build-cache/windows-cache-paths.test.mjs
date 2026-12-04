import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { initializeWindowsCachePaths, resolveWindowsCachePaths, runWindowsCachePaths } from "./windows-cache-paths.mjs";

const environment = {
	GITHUB_WORKSPACE: "C:\\actions-runner\\_work\\electrobun\\electrobun",
	ProgramData: "C:\\ProgramData",
	NSC_CACHE_PATH: "K:\\cache",
};
const key = (path) => win32.normalize(path).replace(/\\+$/, "").toLowerCase();
const directory = { isDirectory: () => true, isSymbolicLink: () => false };
const junction = { isDirectory: () => false, isSymbolicLink: () => true };
const file = { isDirectory: () => false, isSymbolicLink: () => false };

function fixture() {
	const initialized = initializeWindowsCachePaths(environment);
	const links = new Map(initialized.paths.map(({ path }) => [key(path), junction]));
	const canonical = new Map([[key(environment.NSC_CACHE_PATH), environment.NSC_CACHE_PATH]]);
	const stats = new Map([[key(environment.NSC_CACHE_PATH), directory]]);
	const targets = initialized.paths.map(({ name, path }) => {
		const target = win32.join(environment.NSC_CACHE_PATH, "retained", name);
		canonical.set(key(path), target);
		stats.set(key(target), directory);
		return target;
	});
	const calls = [];
	function read(map, path, operation) {
		calls.push([operation, path]);
		if (!map.has(key(path))) throw Object.assign(new Error("private filesystem detail"), { code: "ENOENT" });
		return map.get(key(path));
	}
	const filesystem = {
		lstatSync: (path) => read(links, path, "lstat"),
		realpathSync: (path) => read(canonical, path, "realpath"),
		statSync: (path) => read(stats, path, "stat"),
	};
	function setTarget(index, target, stat = directory) {
		canonical.set(key(initialized.paths[index].path), target);
		const normalized = target.startsWith("\\\\?\\") ? target.slice(4) : target;
		stats.set(key(normalized), stat);
	}
	return { initialized, links, canonical, stats, targets, calls, filesystem, setTarget };
}

test("initialize derives exactly six fixed paths without consulting the filesystem or cache root", () => {
	const result = runWindowsCachePaths("initialize", {
		platform: "win32",
		environment: { ...environment, NSC_CACHE_PATH: undefined, CACHE_PATH: "C:\\ignored" },
		filesystem: new Proxy({}, { get() { throw new Error("Unexpected filesystem access"); } }),
	});
	assert.deepEqual(result, {
		schema: 1,
		cacheRoot: null,
		zigGlobal: "C:\\ProgramData\\Electrobun-CI-Cache\\zig-global",
		paths: [
			{ name: "vendors", path: `${environment.GITHUB_WORKSPACE}\\package\\vendors` },
			{ name: "zig-global", path: "C:\\ProgramData\\Electrobun-CI-Cache\\zig-global" },
			...["core", "ui-core", "launcher", "extractor"].map((name) => ({ name: `zig-${name}`, path: `${environment.GITHUB_WORKSPACE}\\package\\src\\${name}\\.zig-cache` })),
		],
	});
	assert.ok(result.paths.every((entry) => !Object.hasOwn(entry, "target")));
});

test("Windows environment casing and harmless path separators are normalized", () => {
	const result = initializeWindowsCachePaths({ github_workspace: "c:/repo/", PROGRAMDATA: "D:/ProgramData/" });
	assert.equal(result.paths[0].path, "c:\\repo\\package\\vendors");
	assert.equal(result.zigGlobal, "D:\\ProgramData\\Electrobun-CI-Cache\\zig-global");
	assert.throws(() => initializeWindowsCachePaths({ ...environment, PROGRAMDATA: "D:\\other" }), /Conflicting ProgramData/);
	assert.deepEqual(initializeWindowsCachePaths({ ...environment, PROGRAMDATA: environment.ProgramData }), initializeWindowsCachePaths(environment));
});

test("input paths reject relative, UNC, device, control, traversal, ADS and ambiguous spellings", () => {
	const invalid = [undefined, "", "relative", "C:relative", "\\root-relative", "\\\\server\\share", "\\\\?\\C:\\cache", "\\\\.\\C:\\cache", "C:\\bad\npath", "C:\\bad\rpath", "C:\\bad\0path", "C:\\bad\tpath", "C:\\repo\\..\\elsewhere", "C:\\repo\\.\\child", "C:\\cache:stream", "C:\\trailing.", "C:\\trailing ", "C:\\CON", "C:\\nul.txt", "C:\\wild*card", "C:\\quote\"path"];
	for (const value of invalid) {
		for (const name of ["GITHUB_WORKSPACE", "ProgramData"]) {
			assert.throws(() => initializeWindowsCachePaths({ ...environment, [name]: value }), /Windows path|local drive|Windows path component/);
		}
		const mock = fixture();
		assert.throws(() => resolveWindowsCachePaths({ ...environment, NSC_CACHE_PATH: value }, mock.filesystem), /Windows path|local drive|Windows path component/);
		assert.equal(mock.calls.length, 0);
	}
});

test("valid junctions return canonical targets, preserving the six fixed source paths", () => {
	const mock = fixture();
	const result = resolveWindowsCachePaths(environment, mock.filesystem);
	assert.deepEqual(result, {
		schema: 1,
		cacheRoot: environment.NSC_CACHE_PATH,
		paths: mock.initialized.paths.map((path, index) => ({ ...path, target: mock.targets[index] })),
	});
	assert.equal(mock.calls.filter(([operation]) => operation === "lstat").length, 6);
});

test("canonical root and targets are compared case-insensitively with strict component boundaries", () => {
	const mock = fixture();
	mock.canonical.set(key(environment.NSC_CACHE_PATH), "k:\\CACHE\\");
	mock.setTarget(0, "K:/cache/retained/VENDORS/");
	mock.setTarget(1, "k:\\CACHE\\retained\\vendors-other");
	assert.equal(resolveWindowsCachePaths(environment, mock.filesystem).paths.length, 6);
	for (const target of ["K:\\cache", "K:\\CACHE\\", "K:\\cache-other\\vendors", "K:\\cached\\vendors", "J:\\cache\\vendors"]) {
		mock.setTarget(0, target);
		assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /strictly inside/);
	}
});

test("canonical extended drive paths are accepted, but extended UNC and device targets are rejected", () => {
	const mock = fixture();
	mock.canonical.set(key(environment.NSC_CACHE_PATH), "\\\\?\\K:\\cache");
	mock.setTarget(0, "\\\\?\\K:\\cache\\retained\\vendors");
	assert.equal(resolveWindowsCachePaths(environment, mock.filesystem).paths[0].target, "K:\\cache\\retained\\vendors");
	for (const target of ["\\\\?\\UNC\\host\\share", "\\\\.\\K:\\cache\\vendors", "\\\\host\\share\\vendors"]) {
		mock.setTarget(0, target);
		assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /absolute local drive/);
	}
});

test("missing or non-directory cache roots fail before any source junction inspection", () => {
	for (const change of [
		(mock) => mock.canonical.delete(key(environment.NSC_CACHE_PATH)),
		(mock) => mock.stats.delete(key(environment.NSC_CACHE_PATH)),
		(mock) => mock.stats.set(key(environment.NSC_CACHE_PATH), file),
	]) {
		const mock = fixture();
		change(mock);
		assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /NSC_CACHE_PATH/);
		assert.equal(mock.calls.filter(([operation]) => operation === "lstat").length, 0);
	}
});

test("all six source paths must be links, never ordinary directories or files", () => {
	for (let index = 0; index < 6; index++) {
		for (const stat of [undefined, directory, file]) {
			const mock = fixture();
			const source = key(mock.initialized.paths[index].path);
			if (stat) mock.links.set(source, stat); else mock.links.delete(source);
			assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /cache path/);
		}
	}
});

test("broken links, file targets and junction chains escaping the cache fail closed", () => {
	for (let index = 0; index < 6; index++) {
		const missing = fixture();
		missing.canonical.delete(key(missing.initialized.paths[index].path));
		assert.throws(() => resolveWindowsCachePaths(environment, missing.filesystem), /cache target/);
		const fileTarget = fixture();
		fileTarget.setTarget(index, fileTarget.targets[index], file);
		assert.throws(() => resolveWindowsCachePaths(environment, fileTarget.filesystem), /must resolve to a directory/);
		const outside = fixture();
		// realpath has followed every junction in a chain, including ancestors.
		outside.setTarget(index, "C:\\outside\\redirected-target");
		assert.throws(() => resolveWindowsCachePaths(environment, outside.filesystem), /strictly inside/);
	}
});

test("canonical duplicate and parent/child targets are rejected in either order", () => {
	for (const pair of [
		["K:\\cache\\shared", "k:/CACHE/shared/"],
		["K:\\cache\\parent", "K:\\cache\\parent\\child"],
		["K:\\cache\\parent\\child", "K:\\cache\\parent"],
	]) {
		const mock = fixture();
		mock.setTarget(0, pair[0]);
		mock.setTarget(5, pair[1]);
		assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /targets overlap/);
	}
});

test("canonical aliases of the cache root use the real root, not its lexical prefix", () => {
	const mock = fixture();
	mock.canonical.set(key(environment.NSC_CACHE_PATH), "L:\\actual-cache");
	mock.stats.set(key("L:\\actual-cache"), directory);
	mock.initialized.paths.forEach((entry, index) => mock.setTarget(index, `L:\\actual-cache\\${entry.name}`));
	assert.equal(resolveWindowsCachePaths(environment, mock.filesystem).cacheRoot, "L:\\actual-cache");
	mock.setTarget(0, "K:\\cache\\lexically-inside-but-not-the-volume");
	assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /strictly inside/);
});

test("command dispatch requires Windows and accepts no arbitrary path command", () => {
	assert.throws(() => runWindowsCachePaths("initialize", { platform: "darwin", environment }), /require Windows/);
	assert.throws(() => runWindowsCachePaths("C:\\arbitrary", { platform: "win32", environment }), /Usage/);
	const script = fileURLToPath(new URL("./windows-cache-paths.mjs", import.meta.url));
	const result = spawnSync(process.execPath, [script, "resolve", "--path=C:\\arbitrary"], { encoding: "utf8" });
	assert.equal(result.status, 1);
	assert.equal(result.stdout, "");
	assert.match(result.stderr, /Usage/);
	if (process.platform !== "win32") {
		const nonWindows = spawnSync(process.execPath, [script, "initialize"], { encoding: "utf8" });
		assert.equal(nonWindows.status, 1);
		assert.equal(nonWindows.stdout, "");
		assert.match(nonWindows.stderr, /require Windows/);
	}
});

test("real Windows junctions resolve through native realpath and reject an escaping replacement", { skip: process.platform !== "win32" }, () => {
	const root = fs.mkdtempSync(join(tmpdir(), "electrobun-cache-paths-"));
	try {
		const env = { GITHUB_WORKSPACE: join(root, "workspace"), ProgramData: join(root, "ProgramData"), NSC_CACHE_PATH: join(root, "cache") };
		const expected = initializeWindowsCachePaths(env);
		for (const { name, path } of expected.paths) {
			const target = join(env.NSC_CACHE_PATH, name);
			fs.mkdirSync(target, { recursive: true });
			fs.mkdirSync(dirname(path), { recursive: true });
			fs.symlinkSync(target, path, "junction");
		}
		assert.equal(resolveWindowsCachePaths(env).paths.length, 6);
		fs.unlinkSync(expected.paths[0].path);
		const outside = join(root, "outside");
		fs.mkdirSync(outside);
		fs.symlinkSync(outside, expected.paths[0].path, "junction");
		assert.throws(() => resolveWindowsCachePaths(env), /strictly inside/);
	} finally {
		fs.rmSync(root, { recursive: true, force: true });
	}
});
