import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { initializeWindowsCachePaths, resolveWindowsCachePaths, resolveWindowsRuntimePaths, runWindowsCachePaths } from "./windows-cache-paths.mjs";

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
	canonical.set(key(environment.GITHUB_WORKSPACE), environment.GITHUB_WORKSPACE);
	stats.set(key(environment.GITHUB_WORKSPACE), directory);
	for (const { path, parent } of initialized.runtimePaths) {
		for (const value of [path, parent]) {
			links.set(key(value), directory);
			canonical.set(key(value), value);
			stats.set(key(value), directory);
		}
	}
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
	function setRuntimeTarget(index, parentTarget, target = win32.join(parentTarget, "tmp")) {
		const runtime = initialized.runtimePaths[index];
		canonical.set(key(runtime.parent), parentTarget);
		canonical.set(key(runtime.path), target);
		for (const value of [parentTarget, target]) stats.set(key(value.startsWith("\\\\?\\") ? value.slice(4) : value), directory);
	}
	return { initialized, links, canonical, stats, targets, calls, filesystem, setTarget, setRuntimeTarget };
}

test("initialize derives exactly six mounts and four ordinary runtime paths without filesystem access", () => {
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
			...["core", "ui-core", "launcher", "extractor"].map((name) => ({ name: `zig-${name}`, path: `${environment.GITHUB_WORKSPACE}\\package\\src\\${name}\\.zig-cache\\compiler` })),
		],
		runtimePaths: ["core", "ui-core", "launcher", "extractor"].map((name) => ({
			name: `zig-${name}-tmp`,
			path: `${environment.GITHUB_WORKSPACE}\\package\\src\\${name}\\.zig-cache\\tmp`,
			parent: `${environment.GITHUB_WORKSPACE}\\package\\src\\${name}\\.zig-cache`,
		})),
	});
	assert.ok(result.paths.every((entry) => !Object.hasOwn(entry, "target")));
	assert.ok(result.runtimePaths.every((entry) => !Object.hasOwn(entry, "target") && !Object.hasOwn(entry, "parentTarget")));
	assert.ok(!Object.hasOwn(result, "zigLocal"));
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

test("valid junctions return six canonical targets and validate all ordinary runtime directories", () => {
	const mock = fixture();
	const result = resolveWindowsCachePaths(environment, mock.filesystem);
	assert.deepEqual(result, {
		schema: 1,
		cacheRoot: environment.NSC_CACHE_PATH,
		paths: mock.initialized.paths.map((path, index) => ({ ...path, target: mock.targets[index] })),
		runtimePaths: mock.initialized.runtimePaths.map((entry) => ({ ...entry, target: entry.path, parentTarget: entry.parent })),
	});
	assert.equal(mock.calls.filter(([operation]) => operation === "lstat").length, 14);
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

test("all six mount paths must be links, never ordinary directories or files", () => {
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

test("runtime-resolve checks ordinary runtime directories before any cache mounts exist", () => {
	const mock = fixture();
	for (const { path } of mock.initialized.paths) {
		mock.links.delete(key(path));
		mock.canonical.delete(key(path));
	}
	const result = runWindowsCachePaths("runtime-resolve", { platform: "win32", environment, filesystem: mock.filesystem });
	assert.deepEqual(result, {
		schema: 1,
		cacheRoot: environment.NSC_CACHE_PATH,
		paths: mock.initialized.paths,
		runtimePaths: mock.initialized.runtimePaths.map((entry) => ({ ...entry, target: entry.path, parentTarget: entry.parent })),
	});
	assert.equal(mock.calls.filter(([operation]) => operation === "lstat").length, 8);
	assert.throws(() => resolveWindowsCachePaths(environment, mock.filesystem), /vendors cache path/);
});

test("every runtime parent and tmp must exist as an ordinary directory on every resolve", () => {
	for (let index = 0; index < 4; index++) {
		for (const field of ["parent", "path"]) {
			for (const stat of [undefined, junction, file, { isDirectory: () => true, isSymbolicLink: () => true }]) {
				for (const resolver of [resolveWindowsRuntimePaths, resolveWindowsCachePaths]) {
					const mock = fixture();
					const source = key(mock.initialized.runtimePaths[index][field]);
					if (stat) mock.links.set(source, stat); else mock.links.delete(source);
					assert.throws(() => resolver(environment, mock.filesystem), /runtime (parent|path)/);
				}
			}
		}
	}
});

test("runtime canonical resolution rejects missing and non-directory targets", () => {
	for (const field of ["parent", "path"]) {
		for (const change of [
			(mock, path) => mock.canonical.delete(key(path)),
			(mock, path) => mock.stats.delete(key(path)),
			(mock, path) => mock.stats.set(key(path), file),
		]) {
			const mock = fixture();
			change(mock, mock.initialized.runtimePaths[0][field]);
			assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /runtime (parent|path)/);
		}
	}
});

test("workspace must resolve to an existing directory before runtime paths are trusted", () => {
	for (const change of [
		(mock) => mock.canonical.delete(key(environment.GITHUB_WORKSPACE)),
		(mock) => mock.stats.set(key(environment.GITHUB_WORKSPACE), file),
	]) {
		const mock = fixture();
		change(mock);
		assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /GITHUB_WORKSPACE/);
	}
});

test("runtime ancestry uses the canonical workspace and permits ordinary paths beneath an alias", () => {
	const mock = fixture();
	const actualWorkspace = "D:\\actual-repo";
	mock.canonical.set(key(environment.GITHUB_WORKSPACE), actualWorkspace);
	mock.stats.set(key(actualWorkspace), directory);
	for (const [index, entry] of mock.initialized.runtimePaths.entries()) {
		mock.setRuntimeTarget(index, win32.join(actualWorkspace, win32.relative(environment.GITHUB_WORKSPACE, entry.parent)));
	}
	const result = resolveWindowsCachePaths(environment, mock.filesystem);
	assert.equal(result.runtimePaths[0].parentTarget, "D:\\actual-repo\\package\\src\\core\\.zig-cache");
	mock.setRuntimeTarget(0, mock.initialized.runtimePaths[0].parent);
	assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /strictly inside GITHUB_WORKSPACE/);
});

test("runtime parents and tmp cannot escape the workspace through an intermediate junction", () => {
	for (const target of [environment.GITHUB_WORKSPACE, `${environment.GITHUB_WORKSPACE}-other\\.zig-cache`, "C:\\outside\\.zig-cache", "D:\\repo\\.zig-cache"]) {
		const mock = fixture();
		mock.setRuntimeTarget(0, target);
		assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /strictly inside GITHUB_WORKSPACE/);
	}
	const mock = fixture();
	mock.setRuntimeTarget(0, mock.initialized.runtimePaths[0].parent, "C:\\outside\\tmp");
	assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /strictly inside GITHUB_WORKSPACE/);
});

test("ordinary runtime directories are disjoint from the real cache root in both directions", () => {
	const runtime = fixture().initialized.runtimePaths[0];
	for (const cacheRoot of [runtime.parent, runtime.path, win32.dirname(runtime.parent), win32.join(runtime.path, "backing-cache")]) {
		const mock = fixture();
		mock.canonical.set(key(environment.NSC_CACHE_PATH), cacheRoot);
		mock.stats.set(key(cacheRoot), directory);
		assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /must be disjoint from NSC_CACHE_PATH/);
	}
});

test("ordinary runtime directories may share a lexical prefix with a disjoint cache root", () => {
	const mock = fixture();
	const cacheRoot = `${mock.initialized.runtimePaths[0].parent}-other`;
	mock.canonical.set(key(environment.NSC_CACHE_PATH), cacheRoot);
	mock.stats.set(key(cacheRoot), directory);
	assert.equal(resolveWindowsRuntimePaths(environment, mock.filesystem).cacheRoot, cacheRoot);
});

test("tmp must resolve to the immediate tmp child of its own ordinary parent", () => {
	const mock = fixture();
	const parent = mock.initialized.runtimePaths[0].parent;
	for (const target of [parent, `${parent}-other\\tmp`, win32.join(parent, "nested", "tmp"), mock.initialized.runtimePaths[1].path]) {
		mock.setRuntimeTarget(0, parent, target);
		assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /directly beneath its parent/);
	}
});

test("canonical runtime parent aliases and overlapping parents fail before mounting", () => {
	const first = fixture().initialized.runtimePaths[0].parent;
	for (const second of [first.toUpperCase(), win32.join(first, "nested"), win32.dirname(first)]) {
		const mock = fixture();
		mock.setRuntimeTarget(1, second);
		assert.throws(() => resolveWindowsRuntimePaths(environment, mock.filesystem), /parentTargets overlap/);
	}
});

test("canonical runtime casing and extended local drive paths are normalized", () => {
	const mock = fixture();
	const parent = mock.initialized.runtimePaths[0].parent;
	mock.setRuntimeTarget(0, `\\\\?\\${parent.toUpperCase()}`, `${parent}\\TMP`);
	const result = resolveWindowsRuntimePaths(environment, mock.filesystem);
	assert.equal(result.runtimePaths[0].parentTarget, parent.toUpperCase());
	assert.equal(result.runtimePaths[0].target, `${parent}\\TMP`);
});

test("initialization rejects lexical overlap between cache mounts and ordinary runtime parents", () => {
	for (const programData of [
		win32.join(environment.GITHUB_WORKSPACE, "package", "vendors"),
		win32.join(environment.GITHUB_WORKSPACE, "package", "src", "core", ".zig-cache"),
	]) assert.throws(() => initializeWindowsCachePaths({ ...environment, ProgramData: programData }), /paths overlap/);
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
		fs.mkdirSync(env.NSC_CACHE_PATH, { recursive: true });
		for (const { path } of expected.runtimePaths) fs.mkdirSync(path, { recursive: true });
		assert.equal(resolveWindowsRuntimePaths(env).runtimePaths.length, 4);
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
		fs.unlinkSync(expected.paths[0].path);
		fs.symlinkSync(join(env.NSC_CACHE_PATH, "vendors"), expected.paths[0].path, "junction");
		fs.rmdirSync(expected.runtimePaths[0].path);
		fs.symlinkSync(join(env.NSC_CACHE_PATH, "zig-core"), expected.runtimePaths[0].path, "junction");
		assert.throws(() => resolveWindowsCachePaths(env), /must be an ordinary directory/);
	} finally {
		fs.rmSync(root, { recursive: true, force: true });
	}
});
