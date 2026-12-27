import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, readlinkSync, realpathSync, renameSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, relative, sep } from "node:path";
import test from "node:test";
import { MACOS_VENDOR_INPUTS, METADATA_FILENAME, VENDOR_INPUTS, WINDOWS_VENDOR_INPUTS, collectWindowsIdentity, initializeDesktopRuntimeRoots, runCacheCommand, vendorFingerprint } from "./namespace-build-cache.mjs";

const LINUX_INPUTS = [
	"package/build.ts",
	"package/src/shared/build-dependencies.ts",
	"package/src/shared/cef-version.ts",
	"package/src/shared/rust-version.ts",
	"package/src/shared/go-version.ts",
	"package/src/shared/odin-version.ts",
];
const MACOS_RELEASE_INPUT = "package/scripts/macos-release.js";
const WINDOWS_ENVIRONMENT_INPUT = "package/scripts/windows-msvc-environment.mjs";
const WINDOWS_TARGET_INPUT = "package/src/shared/windows-build-target.ts";
const CEF_RECIPE_INPUT = "package/scripts/cef-wrapper-recipe.ts";
const DESKTOP_INPUTS = [...LINUX_INPUTS, CEF_RECIPE_INPUT, MACOS_RELEASE_INPUT, WINDOWS_ENVIRONMENT_INPUT, WINDOWS_TARGET_INPUT];
const MACOS_IDENTITY_KEYS = [
	"arch", "osVersion", "osBuild", "developerDir", "xcode", "clang", "clangPath",
	"sdkPath", "sdkVersion", "sdkBuild", "cmake",
];
const WINDOWS_IDENTITY_KEYS = [
	"arch", "osBuild", "msvcToolset", "compilerVersion", "linkerVersion", "windowsSdk",
	"ucrtVersion", "cmake", "cmakeGenerator", "tarVersion", "tarSha256",
];
const ZIG_PROJECTS = ["core", "ui-core", "launcher", "extractor"];
const DESKTOP_MOUNT_NAMES = ["vendors", "zig-global", ...ZIG_PROJECTS.map((name) => `zig-${name}`)];

test("Windows identity command preserves bounded failure diagnostics without stdout or arguments", () => {
	const invoke = (script) => collectWindowsIdentity({ command: process.execPath, args: ["-e", script], timeout: 5_000 });
	assert.deepEqual(invoke('process.stderr.write("unused diagnostic"); process.stdout.write(JSON.stringify({ arch: "x64" }))'), { arch: "x64" });
	assert.throws(() => invoke('process.stdout.write("PRIVATE_STDOUT"); process.stderr.write("\\u001b[31mSelected compiler did not report its version\\u001b[0m\\n"); process.exitCode = 37; // PRIVATE_ARGUMENT'), (error) => {
		assert.match(error.message, /^Windows cache identity command failed \(exit 37\):\nSelected compiler did not report its version$/);
		assert.doesNotMatch(error.message, /PRIVATE_STDOUT|PRIVATE_ARGUMENT|\u001b/);
		return true;
	});
	assert.throws(() => invoke('process.stderr.write("x".repeat(20_000)); process.exitCode = 2'), (error) => {
		assert.match(error.message, /^Windows cache identity command failed \(exit 2\):\nx{8192}\n\[stderr truncated\]$/);
		return true;
	});
});

function directoryLink(target, path) {
	// Windows junctions do not require symlink privileges or Developer Mode.
	symlinkSync(target, path, process.platform === "win32" ? "junction" : "dir");
}

function writeInputs(repositoryRoot, inputs) {
	for (const path of inputs) {
		mkdirSync(dirname(join(repositoryRoot, path)), { recursive: true });
		writeFileSync(join(repositoryRoot, path), `pinned input: ${path}\n`);
	}
}

function temporaryRoot(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-desktop-cache-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	return root;
}

function fixture(t, platform = "darwin") {
	const root = temporaryRoot(t);
	const repositoryRoot = join(root, "repository");
	writeInputs(repositoryRoot, DESKTOP_INPUTS);
	const cacheRoot = join(root, "cache-volume");
	const cacheAlias = join(root, "cache-alias");
	mkdirSync(cacheRoot);
	directoryLink(cacheRoot, cacheAlias);
	const homeDirectory = join(root, "home");
	const globalZig = join(homeDirectory, "Library/Caches/zig");
	const mounts = [
		{ name: "vendors", path: join(repositoryRoot, "package/vendors") },
		{ name: "zig-global", path: globalZig },
		...ZIG_PROJECTS.map((name) => ({ name: `zig-${name}`, path: join(repositoryRoot, "package/src", name, ".zig-cache/compiler") })),
	].map((mount) => ({ ...mount, target: join(cacheAlias, mount.name) }));
	for (const { path, target } of mounts) {
		mkdirSync(target);
		mkdirSync(dirname(path), { recursive: true });
		directoryLink(target, path);
	}
	for (const name of ZIG_PROJECTS) mkdirSync(join(repositoryRoot, "package/src", name, ".zig-cache/tmp"), { recursive: true });
	const environment = {
		NSC_CACHE_PATH: cacheAlias,
		ZIG_GLOBAL_CACHE_DIR: globalZig,
		ZIG_LOCAL_CACHE_DIR: ".zig-cache/compiler",
		ELECTROBUN_CACHE_JOB: "build",
		GITHUB_REF: "refs/tags/v2.0.9-beta.11",
		GITHUB_SHA: "a".repeat(40),
		GITHUB_RUN_ID: "100",
		GITHUB_RUN_ATTEMPT: "1",
		RUNNER_TEMP: join(root, "runner-temp"),
	};
	const identity = platform === "win32" ? {
		platform: "win32", arch: "x64", osBuild: "20348.4000", msvcToolset: "14.44.35207",
		compilerVersion: "Microsoft C/C++ Optimizing Compiler Version 19.44.35207 for x64",
		linkerVersion: "Microsoft Incremental Linker Version 14.44.35207.0",
		windowsSdk: "10.0.26100.0", ucrtVersion: "10.0.26100.0", cmake: "cmake version 3.31.6",
		cmakeGenerator: "Visual Studio 17 2022", tarVersion: "bsdtar 3.8.2 - libarchive 3.8.2",
		tarSha256: "a".repeat(64),
	} : {
		platform: "darwin", arch: "arm64", osVersion: "26.6.2", osBuild: "25G100",
		developerDir: "/Applications/Xcode.app/Contents/Developer",
		xcode: "Xcode 26.4\nBuild version 17F100",
		clang: "Apple clang version 17.0.0",
		clangPath: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++",
		sdkPath: "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.4.sdk",
		sdkVersion: "26.4", sdkBuild: "25E100", cmake: "cmake version 3.31.6",
	};
	const options = { repositoryRoot, environment, identity, homeDirectory, log() {} };
	const run = (command) => runCacheCommand(command, options);
	return { root, repositoryRoot, cacheRoot, cacheAlias, mounts, vendors: mounts[0].path, environment, identity, options, run };
}

test("desktop support preserves the exact Linux schema-1 fingerprint and input list", (t) => {
	const root = temporaryRoot(t);
	writeInputs(root, DESKTOP_INPUTS);
	assert.deepEqual(VENDOR_INPUTS, LINUX_INPUTS);
	assert.deepEqual(MACOS_VENDOR_INPUTS, [...LINUX_INPUTS, CEF_RECIPE_INPUT, MACOS_RELEASE_INPUT]);
	assert.deepEqual(WINDOWS_VENDOR_INPUTS, [...LINUX_INPUTS, CEF_RECIPE_INPUT, WINDOWS_ENVIRONMENT_INPUT, WINDOWS_TARGET_INPUT]);
	const identity = { arch: "x64", osRelease: "Ubuntu 24.04", gcc: "gcc 13", gxx: "g++ 13", cmake: "cmake 3.28" };
	const expected = "f1f0038575abff4cadd7bd4fe12c990f931b27d0376be37bda3f2066b3469736";
	assert.equal(vendorFingerprint(root, identity), expected);
	writeFileSync(join(root, MACOS_RELEASE_INPUT), "changed macOS deployment policy\n");
	writeFileSync(join(root, WINDOWS_ENVIRONMENT_INPUT), "changed Windows compiler environment\n");
	writeFileSync(join(root, CEF_RECIPE_INPUT), "changed desktop CEF flags\n");
	assert.equal(vendorFingerprint(root, identity), expected);
});

function isWithin(parent, path) {
	const child = relative(parent, path);
	return !isAbsolute(child) && child !== ".." && !child.startsWith(`..${sep}`);
}

for (const platform of ["darwin", "win32"]) {
	test(`${platform} uses separate per-project compiler caches and preserves local runtime fixtures through cold and warm preparation`, (t) => {
		const { repositoryRoot, cacheRoot, mounts, environment, run } = fixture(t, platform);
		const runtimeDirectories = [];
		for (const project of ZIG_PROJECTS) {
			const parent = join(repositoryRoot, "package/src", project, ".zig-cache");
			const temporary = join(parent, "tmp");
			writeFileSync(join(temporary, "runtime-fixture"), `${project} runtime fixture`);
			writeFileSync(join(parent, "local-state"), `${project} local state`);
			runtimeDirectories.push({ parent, temporary, project, parentInode: lstatSync(parent).ino, temporaryInode: lstatSync(temporary).ino });
		}
		mkdirSync(environment.RUNNER_TEMP);
		writeFileSync(join(environment.RUNNER_TEMP, "runtime-fixture"), "job temporary data");
		environment.TMPDIR = environment.RUNNER_TEMP;
		environment.TMP = environment.RUNNER_TEMP;
		environment.TEMP = environment.RUNNER_TEMP;
		for (const { path } of mounts.slice(1)) writeFileSync(join(path, "compiler-data"), "reusable compiler output");
		const cold = run("prepare");
		assert.equal(cold.status, "cold");
		run("record");
		environment.GITHUB_REF = "refs/tags/v2.0.9-beta.12";
		environment.GITHUB_RUN_ID = "101";
		environment.ELECTROBUN_CACHE_JOB = "vm";
		const warm = run("prepare");
		assert.equal(warm.status, "reused");
		for (const report of [cold, warm]) {
			assert.deepEqual(report.mounts.map(({ name }) => name), DESKTOP_MOUNT_NAMES);
			assert.deepEqual(report.mounts.map(({ path }) => path), mounts.map(({ path }) => path));
			assert.deepEqual(report.runtimePaths.map(({ name }) => name), ZIG_PROJECTS.map((name) => `zig-${name}-tmp`));
			assert.deepEqual(report.runtimePaths.map(({ path }) => path), runtimeDirectories.map(({ temporary }) => temporary));
			for (const temporary of [...runtimeDirectories.map(({ temporary }) => temporary), environment.RUNNER_TEMP]) {
				assert.ok(report.mounts.every(({ path }) => !isWithin(path, temporary) && !isWithin(temporary, path)), temporary);
				assert.equal(isWithin(realpathSync(cacheRoot), realpathSync(temporary)), false, temporary);
			}
		}
		for (const { parent, temporary, project, parentInode, temporaryInode } of runtimeDirectories) {
			assert.equal(lstatSync(parent).isDirectory(), true);
			assert.equal(lstatSync(parent).isSymbolicLink(), false);
			assert.equal(lstatSync(parent).ino, parentInode);
			assert.equal(lstatSync(temporary).isDirectory(), true);
			assert.equal(lstatSync(temporary).isSymbolicLink(), false);
			assert.equal(lstatSync(temporary).ino, temporaryInode);
			assert.equal(isWithin(realpathSync(cacheRoot), realpathSync(parent)), false);
			assert.equal(readFileSync(join(parent, "local-state"), "utf8"), `${project} local state`);
			assert.equal(readFileSync(join(temporary, "runtime-fixture"), "utf8"), `${project} runtime fixture`);
		}
		assert.equal(readFileSync(join(environment.RUNNER_TEMP, "runtime-fixture"), "utf8"), "job temporary data");
		for (const { path } of mounts.slice(1)) assert.equal(readFileSync(join(path, "compiler-data"), "utf8"), "reusable compiler output");
	});

	test(`${platform} invalidates the vendor volume when static CEF flags change`, (t) => {
		const { repositoryRoot, vendors, run } = fixture(t, platform);
		const first = run("prepare");
		writeFileSync(join(vendors, "stale"), "old CEF wrapper");
		run("record");
		writeFileSync(join(repositoryRoot, CEF_RECIPE_INPUT), "changed CEF wrapper flags\n");
		const next = run("prepare");
		assert.equal(next.reason, "fingerprint-changed");
		assert.notEqual(next.fingerprint, first.fingerprint);
		assert.equal(existsSync(join(vendors, "stale")), false);
	});

	test(`${platform} rejects successful vendor metadata from the former whole-directory compiler cache layout`, (t) => {
		const { repositoryRoot, vendors, identity, run } = fixture(t, platform);
		const hash = (value) => createHash("sha256").update(value).digest("hex");
		// This is the previous desktop fingerprint format, before a layout
		// discriminator separated dedicated compiler storage from whole
		// project .zig-cache mounts that also held runtime fixtures.
		const withoutLayout = (inputs) => hash(JSON.stringify({
			schema: 1, platform,
			identity: Object.fromEntries((platform === "darwin" ? MACOS_IDENTITY_KEYS : WINDOWS_IDENTITY_KEYS).map((key) => [key, identity[key]])),
			inputs: inputs.map((path) => [path, hash(readFileSync(join(repositoryRoot, path)))]),
		}));
		const oldFingerprint = withoutLayout([...LINUX_INPUTS, platform === "darwin" ? MACOS_RELEASE_INPUT : WINDOWS_ENVIRONMENT_INPUT]);
		const first = run("prepare");
		assert.notEqual(first.fingerprint, oldFingerprint);
		// A change in the input list must not mask loss of the layout discriminator.
		assert.notEqual(first.fingerprint, withoutLayout(platform === "darwin" ? MACOS_VENDOR_INPUTS : WINDOWS_VENDOR_INPUTS));
		run("record");
		const metadataPath = join(vendors, METADATA_FILENAME);
		const metadata = JSON.parse(readFileSync(metadataPath, "utf8"));
		writeFileSync(metadataPath, JSON.stringify({ ...metadata, fingerprint: oldFingerprint }));
		writeFileSync(join(vendors, "stale-layout"), "old layout vendor output");
		const next = run("prepare");
		assert.equal(next.status, "cold");
		assert.equal(next.reason, "fingerprint-changed");
		assert.equal(existsSync(join(vendors, "stale-layout")), false);
	});
}

for (const project of ZIG_PROJECTS) {
	for (const invalid of ["parent-junction", "escaping-tmp-junction"]) {
		test(`desktop rejects ${project} ${invalid} before invalidating vendor data`, (t) => {
			const { repositoryRoot, cacheRoot, vendors, run } = fixture(t);
			const parent = join(repositoryRoot, "package/src", project, ".zig-cache");
			const escaped = join(cacheRoot, `runtime-${project}`);
			writeFileSync(join(vendors, "keep"), "vendor data before validation");
			if (invalid === "parent-junction") {
				// All six compiler/vendor mounts still resolve to valid targets:
				// only the ordinary runtime parent invariant is broken.
				renameSync(parent, escaped);
				directoryLink(escaped, parent);
			} else {
				mkdirSync(escaped);
				rmSync(join(parent, "tmp"), { recursive: true });
				directoryLink(escaped, join(parent, "tmp"));
			}
			writeFileSync(join(escaped, "runtime-fixture"), "runtime data before validation");
			assert.throws(() => run("prepare"));
			assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
			assert.equal(readFileSync(join(escaped, "runtime-fixture"), "utf8"), "runtime data before validation");
			assert.equal(existsSync(join(vendors, METADATA_FILENAME)), false);
		});
	}
}

test("desktop rejects an ordinary compiler cache parent reached through an escaped repository ancestor", (t) => {
	const { root, repositoryRoot, vendors, run } = fixture(t);
	const project = join(repositoryRoot, "package/src/core");
	const outside = join(root, "outside-project");
	writeFileSync(join(vendors, "keep"), "vendor data before validation");
	renameSync(project, outside);
	directoryLink(outside, project);
	writeFileSync(join(outside, ".zig-cache/runtime-fixture"), "escaped runtime data");
	assert.equal(lstatSync(join(project, ".zig-cache")).isDirectory(), true);
	assert.throws(() => run("prepare"));
	assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
	assert.equal(readFileSync(join(outside, ".zig-cache/runtime-fixture"), "utf8"), "escaped runtime data");
});

test("desktop refuses a non-directory runtime tmp path before vendor invalidation", (t) => {
	const { repositoryRoot, vendors, run } = fixture(t);
	const temporary = join(repositoryRoot, "package/src/core/.zig-cache/tmp");
	rmSync(temporary, { recursive: true });
	writeFileSync(temporary, "not a temporary directory");
	writeFileSync(join(vendors, "keep"), "vendor data before validation");
	assert.throws(() => run("prepare"));
	assert.equal(readFileSync(temporary, "utf8"), "not a temporary directory");
	assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
});

function runtimeOnlyFixture(t) {
	const root = temporaryRoot(t);
	const repositoryRoot = join(root, "repository");
	const cacheRoot = join(root, "cache-volume");
	const cacheAlias = join(root, "cache-alias");
	mkdirSync(cacheRoot);
	directoryLink(cacheRoot, cacheAlias);
	for (const name of ZIG_PROJECTS) mkdirSync(join(repositoryRoot, "package/src", name), { recursive: true });
	return { root, repositoryRoot, cacheRoot, cacheAlias };
}

test("desktop runtime initialization creates only ordinary local parents and tmp directories and preserves existing fixtures", (t) => {
	const { repositoryRoot, cacheRoot, cacheAlias } = runtimeOnlyFixture(t);
	const initialized = initializeDesktopRuntimeRoots(repositoryRoot, cacheAlias);
	assert.equal(initialized.length, 4);
	for (const name of ZIG_PROJECTS) {
		const parent = join(repositoryRoot, "package/src", name, ".zig-cache");
		const temporary = join(parent, "tmp");
		assert.deepEqual(readdirSync(parent), ["tmp"]);
		for (const path of [parent, temporary]) {
			assert.equal(lstatSync(path).isDirectory(), true);
			assert.equal(lstatSync(path).isSymbolicLink(), false);
			assert.equal(isWithin(realpathSync(cacheRoot), realpathSync(path)), false);
		}
		writeFileSync(join(temporary, "keep"), `${name} runtime fixture`);
	}
	assert.deepEqual(initializeDesktopRuntimeRoots(repositoryRoot, cacheAlias), initialized);
	assert.deepEqual(readdirSync(cacheRoot), []);
	for (const name of ZIG_PROJECTS) {
		assert.equal(readFileSync(join(repositoryRoot, "package/src", name, ".zig-cache/tmp/keep"), "utf8"), `${name} runtime fixture`);
	}
});

for (const redirected of ["parent", "tmp", "project-ancestor"]) {
	test(`desktop runtime initialization refuses a redirected ${redirected} without traversing it`, (t) => {
		const { root, repositoryRoot, cacheRoot, cacheAlias } = runtimeOnlyFixture(t);
		const project = join(repositoryRoot, "package/src/core");
		const parent = join(project, ".zig-cache");
		const target = join(cacheRoot, "redirected");
		mkdirSync(target);
		writeFileSync(join(target, "keep"), "Namespace data");
		if (redirected === "parent") directoryLink(target, parent);
		if (redirected === "tmp") {
			mkdirSync(parent);
			directoryLink(target, join(parent, "tmp"));
		}
		const outsideSource = join(root, "outside-source");
		if (redirected === "project-ancestor") {
			renameSync(join(repositoryRoot, "package/src"), outsideSource);
			directoryLink(outsideSource, join(repositoryRoot, "package/src"));
		}
		assert.throws(() => initializeDesktopRuntimeRoots(repositoryRoot, cacheAlias));
		assert.deepEqual(readdirSync(target), ["keep"]);
		assert.equal(readFileSync(join(target, "keep"), "utf8"), "Namespace data");
		if (redirected === "project-ancestor") {
			for (const name of ZIG_PROJECTS) assert.deepEqual(readdirSync(join(outsideSource, name)), []);
		}
	});
}

test("macOS invalidation preserves linked roots and external child-link targets", (t) => {
	const { root, cacheRoot, cacheAlias, mounts, vendors, run } = fixture(t);
	const before = mounts.map(({ path }) => ({ inode: lstatSync(path).ino, link: readlinkSync(path), target: realpathSync(path) }));
	const rootInode = lstatSync(cacheRoot).ino;
	const aliasInode = lstatSync(cacheAlias).ino;
	mkdirSync(join(vendors, "cef"));
	writeFileSync(join(vendors, "cef/stale"), "old vendor binary");
	const outside = join(root, "outside");
	mkdirSync(outside);
	writeFileSync(join(outside, "keep"), "outside data");
	directoryLink(outside, join(vendors, "child-link"));
	for (const { path } of mounts.slice(1)) writeFileSync(join(path, "keep"), "compiler-owned cache");
	const report = run("prepare");
	assert.equal(report.reason, "missing-metadata");
	assert.equal(report.status, "cold");
	assert.deepEqual(readdirSync(vendors), [METADATA_FILENAME]);
	assert.equal(lstatSync(cacheRoot).ino, rootInode);
	assert.equal(lstatSync(cacheAlias).ino, aliasInode);
	for (const [index, { path }] of mounts.entries()) {
		assert.equal(lstatSync(path).isSymbolicLink(), true);
		assert.equal(lstatSync(path).ino, before[index].inode);
		assert.equal(readlinkSync(path), before[index].link);
		assert.equal(realpathSync(path), before[index].target);
	}
	assert.equal(readFileSync(join(outside, "keep"), "utf8"), "outside data");
	for (const { path } of mounts.slice(1)) assert.equal(readFileSync(join(path, "keep"), "utf8"), "compiler-owned cache");
});

for (const mountName of DESKTOP_MOUNT_NAMES) {
	test(`macOS rejects an escaped ${mountName} mount before invalidating any vendor data`, (t) => {
		const { root, mounts, vendors, run } = fixture(t);
		const outside = join(root, "outside");
		mkdirSync(outside);
		writeFileSync(join(outside, "outside-keep"), "outside data");
		const mount = mounts.find(({ name }) => name === mountName);
		unlinkSync(mount.path);
		directoryLink(outside, mount.path);
		writeFileSync(join(vendors, "keep"), "vendor data before validation");
		assert.throws(() => run("prepare"));
		assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
		assert.equal(readFileSync(join(outside, "outside-keep"), "utf8"), "outside data");
	});
}

for (const invalid of ["cache-root-itself", "prefix-sibling", "escaping-link-chain", "regular-directory", "dangling-link", "missing-link", "file-target"]) {
	test(`macOS refuses a ${invalid} vendor mount without changing its destination`, {
		// A file symlink needs privileges on Windows; all directory-boundary
		// cases run there using ordinary junctions.
		skip: invalid === "file-target" && process.platform === "win32",
	}, (t) => {
		const { root, cacheRoot, vendors, run } = fixture(t);
		const outside = invalid === "prefix-sibling" ? `${cacheRoot}-other` : join(root, "outside");
		mkdirSync(outside);
		writeFileSync(join(outside, "keep"), "outside data");
		writeFileSync(join(cacheRoot, "keep"), "cache-root data");
		unlinkSync(vendors);
		if (invalid === "cache-root-itself") directoryLink(cacheRoot, vendors);
		if (invalid === "prefix-sibling") directoryLink(outside, vendors);
		if (invalid === "escaping-link-chain") {
			directoryLink(outside, join(cacheRoot, "escape"));
			directoryLink(join(cacheRoot, "escape"), vendors);
		}
		if (invalid === "regular-directory") {
			mkdirSync(vendors);
			writeFileSync(join(vendors, "keep"), "unmounted directory data");
		}
		if (invalid === "dangling-link") {
			const target = join(cacheRoot, "missing");
			mkdirSync(target);
			directoryLink(target, vendors);
			rmSync(target, { recursive: true });
		}
		if (invalid === "file-target") symlinkSync(join(cacheRoot, "keep"), vendors);
		assert.throws(() => run("prepare"));
		assert.equal(readFileSync(join(outside, "keep"), "utf8"), "outside data");
		assert.equal(readFileSync(join(cacheRoot, "keep"), "utf8"), "cache-root data");
		if (invalid === "regular-directory") assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "unmounted directory data");
	});
}

test("desktop requires an existing Namespace volume and explicit Zig global and local cache settings", (t) => {
	const { root, vendors, environment, run } = fixture(t);
	writeFileSync(join(vendors, "keep"), "vendor data before validation");
	for (const key of ["NSC_CACHE_PATH", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR"]) {
		const previous = environment[key];
		delete environment[key];
		assert.throws(() => run("prepare"));
		environment[key] = previous;
	}
	environment.NSC_CACHE_PATH = join(root, "missing-volume");
	assert.throws(() => run("prepare"));
	assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
});

test("desktop rejects absolute, shared, or redirected local compiler cache settings before vendor invalidation", (t) => {
	const { cacheRoot, vendors, environment, run } = fixture(t);
	writeFileSync(join(vendors, "keep"), "vendor data before validation");
	for (const value of ["", join(cacheRoot, "shared-local"), ".zig-cache", ".zig-cache/tmp", "../compiler", ".zig-cache/compiler/../tmp"]) {
		environment.ZIG_LOCAL_CACHE_DIR = value;
		assert.throws(() => run("prepare"), /ZIG_LOCAL_CACHE_DIR/, value);
		assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
		assert.equal(existsSync(join(vendors, METADATA_FILENAME)), false);
	}
});

for (const [leftName, rightName] of [["vendors", "zig-global"], ["vendors", "zig-core"], ["zig-global", "zig-core"], ["zig-core", "zig-ui-core"]]) {
	for (const overlap of ["same-target", "nested-target"]) {
		test(`desktop rejects ${overlap} overlap between ${leftName} and ${rightName} before invalidation`, (t) => {
			const { mounts, vendors, run } = fixture(t);
			const left = mounts.find(({ name }) => name === leftName);
			const right = mounts.find(({ name }) => name === rightName);
			writeFileSync(join(vendors, "keep"), "vendor data before validation");
			const target = overlap === "same-target" ? left.path : join(left.path, "nested-compiler-cache");
			if (overlap === "nested-target") mkdirSync(target);
			writeFileSync(join(target, "compiler-keep"), "compiler-owned cache");
			unlinkSync(right.path);
			directoryLink(target, right.path);
			assert.throws(() => run("prepare"));
			assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "vendor data before validation");
			assert.equal(readFileSync(join(right.path, "compiler-keep"), "utf8"), "compiler-owned cache");
			assert.equal(lstatSync(left.path).isSymbolicLink(), true);
			assert.equal(lstatSync(right.path).isSymbolicLink(), true);
			assert.equal(existsSync(join(vendors, METADATA_FILENAME)), false);
		});
	}
}

test("macOS record rejects a mount retargeted outside Namespace even with valid prepared metadata", (t) => {
	const { root, vendors, run } = fixture(t);
	run("prepare");
	const prepared = readFileSync(join(vendors, METADATA_FILENAME), "utf8");
	const outside = join(root, "outside");
	mkdirSync(outside);
	writeFileSync(join(outside, METADATA_FILENAME), prepared);
	unlinkSync(vendors);
	directoryLink(outside, vendors);
	assert.throws(() => run("record"));
	assert.equal(readFileSync(join(outside, METADATA_FILENAME), "utf8"), prepared);
});

test("macOS vendor compatibility covers every required selected-toolchain identity field", (t) => {
	const { repositoryRoot, identity } = fixture(t);
	const original = vendorFingerprint(repositoryRoot, identity);
	for (const key of MACOS_IDENTITY_KEYS) {
		assert.notEqual(vendorFingerprint(repositoryRoot, { ...identity, [key]: `${identity[key]} changed` }), original, key);
		for (const value of [undefined, ""]) {
			assert.throws(() => vendorFingerprint(repositoryRoot, { ...identity, [key]: value }), undefined, key);
		}
	}
});

for (const change of ["sdk-build", "vendor-source", "deployment-source"]) {
	test(`macOS ${change} changes discard stale vendors but retain compiler caches`, (t) => {
		const { repositoryRoot, vendors, mounts, identity, run } = fixture(t);
		const first = run("prepare");
		run("record");
		writeFileSync(join(vendors, "stale"), "incompatible vendor binary");
		for (const { path } of mounts.slice(1)) writeFileSync(join(path, "keep"), "compiler-owned cache");
		if (change === "sdk-build") identity.sdkBuild = "25F200";
		else writeFileSync(join(repositoryRoot, change === "vendor-source" ? LINUX_INPUTS[1] : MACOS_RELEASE_INPUT), "changed build policy\n");
		const next = run("prepare");
		assert.equal(next.reason, "fingerprint-changed");
		assert.equal(next.status, "cold");
		assert.notEqual(next.fingerprint, first.fingerprint);
		assert.equal(existsSync(join(vendors, "stale")), false);
		assert.equal(lstatSync(vendors).isSymbolicLink(), true);
		for (const { path } of mounts.slice(1)) assert.equal(readFileSync(join(path, "keep"), "utf8"), "compiler-owned cache");
	});
}

test("macOS build and VM reuse compatible vendors across release tags with separate provenance", (t) => {
	const { repositoryRoot, vendors, environment, run } = fixture(t);
	const first = run("prepare");
	writeFileSync(join(vendors, "cached-binary"), "compatible vendor binary");
	run("record");
	environment.GITHUB_REF = "refs/tags/v2.0.9-beta.12";
	environment.GITHUB_SHA = "b".repeat(40);
	environment.GITHUB_RUN_ID = "101";
	environment.GITHUB_RUN_ATTEMPT = "2";
	environment.ELECTROBUN_CACHE_JOB = "vm";
	writeFileSync(join(repositoryRoot, "package/package.json"), '{"version":"2.0.9-beta.12"}\n');
	const warm = run("prepare");
	assert.equal(warm.status, "reused");
	assert.equal(warm.fingerprint, first.fingerprint);
	assert.equal(warm.previousSuccess.ref, "refs/tags/v2.0.9-beta.11");
	assert.equal(warm.previousSuccess.jobFamily, "build");
	assert.equal(warm.current.ref, environment.GITHUB_REF);
	assert.equal(warm.current.jobFamily, "vm");
	assert.equal(readFileSync(join(vendors, "cached-binary"), "utf8"), "compatible vendor binary");
	run("record");
	assert.equal(JSON.parse(readFileSync(join(vendors, METADATA_FILENAME))).lastSuccess.jobFamily, "vm");
	// A later job that never records success must not bless its partial writes.
	environment.GITHUB_RUN_ID = "102";
	run("prepare");
	writeFileSync(join(vendors, "partial"), "incomplete download");
	environment.GITHUB_RUN_ID = "103";
	assert.equal(run("prepare").reason, "incomplete-previous-job");
	assert.equal(existsSync(join(vendors, "partial")), false);
});

test("macOS disk evidence measures each resolved cache directory rather than its symlink", {
	skip: process.platform !== "darwin",
}, (t) => {
	const { mounts, run } = fixture(t);
	for (const { path } of mounts) writeFileSync(join(path, "allocated-data"), Buffer.alloc(512 * 1024, 0x5a));
	const expected = new Map(mounts.map(({ name, path }) => {
		const output = execFileSync("du", ["-sk", realpathSync(path)], { encoding: "utf8" });
		return [name, Number(output.match(/^\s*(\d+)\s/)[1]) * 1024];
	}));
	const report = run("prepare");
	assert.equal(report.diskUsage.phase, "before-prepare");
	assert.equal(report.diskUsage.paths.length, 6);
	for (const usage of report.diskUsage.paths) {
		assert.equal(usage.bytes, expected.get(usage.name), usage.name);
		assert.ok(usage.bytes > 0, usage.name);
	}
});

test("Windows build and VM reuse compatible CEF across tags while refreshing floating vendor leaves", (t) => {
	const { root, repositoryRoot, vendors, environment, run } = fixture(t, "win32");
	const first = run("prepare");
	for (const name of ["cef", "nuget", "webview2"]) {
		mkdirSync(join(vendors, name));
		writeFileSync(join(vendors, name, "payload"), `${name} cached data`);
	}
	run("record");
	environment.GITHUB_REF = "refs/tags/v2.0.9-beta.12";
	environment.GITHUB_SHA = "b".repeat(40);
	environment.GITHUB_RUN_ID = "101";
	environment.ELECTROBUN_CACHE_JOB = "vm";
	writeFileSync(join(repositoryRoot, "package/package.json"), '{"version":"2.0.9-beta.12"}\n');
	const warm = run("prepare");
	assert.equal(warm.status, "reused");
	assert.equal(warm.fingerprint, first.fingerprint);
	assert.equal(warm.previousSuccess.ref, "refs/tags/v2.0.9-beta.11");
	assert.equal(warm.previousSuccess.jobFamily, "build");
	assert.equal(warm.current.jobFamily, "vm");
	assert.equal(readFileSync(join(vendors, "cef/payload"), "utf8"), "cef cached data");
	for (const name of ["nuget", "webview2"]) assert.equal(existsSync(join(vendors, name)), false, name);
	assert.deepEqual(warm.refreshedVendorLeaves, ["nuget", "webview2"]);
	// A restored leaf may itself be a junction. Refresh must remove the link,
	// preserving its external target and the parent Namespace mount.
	for (const name of ["nuget", "webview2"]) {
		const target = join(root, `outside-${name}`);
		mkdirSync(target);
		writeFileSync(join(target, "keep"), "outside data");
		directoryLink(target, join(vendors, name));
	}
	run("record");
	environment.GITHUB_RUN_ID = "102";
	assert.equal(run("prepare").status, "reused");
	for (const name of ["nuget", "webview2"]) {
		assert.equal(existsSync(join(vendors, name)), false, name);
		assert.equal(readFileSync(join(root, `outside-${name}`, "keep"), "utf8"), "outside data");
	}
	assert.equal(lstatSync(vendors).isSymbolicLink(), true);
	assert.equal(readFileSync(join(vendors, "cef/payload"), "utf8"), "cef cached data");
});

for (const key of WINDOWS_IDENTITY_KEYS) {
	test(`Windows ${key} change invalidates compatible-looking CEF outputs`, (t) => {
		const { vendors, mounts, identity, run } = fixture(t, "win32");
		const first = run("prepare");
		mkdirSync(join(vendors, "cef"));
		writeFileSync(join(vendors, "cef/stale"), "old CEF wrapper");
		for (const { path } of mounts.slice(1)) writeFileSync(join(path, "keep"), "compiler-owned cache");
		run("record");
		identity[key] = key === "tarSha256" ? "b".repeat(64) : `${identity[key]} changed`;
		const next = run("prepare");
		assert.equal(next.status, "cold");
		assert.equal(next.reason, "fingerprint-changed");
		assert.notEqual(next.fingerprint, first.fingerprint);
		assert.equal(existsSync(join(vendors, "cef")), false);
		assert.equal(lstatSync(vendors).isSymbolicLink(), true);
		for (const { path } of mounts.slice(1)) assert.equal(readFileSync(join(path, "keep"), "utf8"), "compiler-owned cache");
	});
}

test("Windows fingerprints reject missing identity and malformed native tar hashes before cache mutation", (t) => {
	const { vendors, identity, options, run } = fixture(t, "win32");
	writeFileSync(join(vendors, "keep"), "unvalidated cache");
	for (const key of WINDOWS_IDENTITY_KEYS) {
		for (const value of [undefined, "", "   "]) {
			options.identity = { ...identity, [key]: value };
			assert.throws(() => run("prepare"), undefined, key);
		}
	}
	for (const tarSha256 of ["a".repeat(63), "a".repeat(65), "g".repeat(64), "../../tar.exe"]) {
		options.identity = { ...identity, tarSha256 };
		assert.throws(() => run("prepare"), /tar identity/);
	}
	assert.equal(readFileSync(join(vendors, "keep"), "utf8"), "unvalidated cache");
	assert.equal(existsSync(join(vendors, METADATA_FILENAME)), false);
});

test("Windows compiler environment source changes invalidate cached vendor outputs", (t) => {
	const { repositoryRoot, vendors, run } = fixture(t, "win32");
	const first = run("prepare");
	writeFileSync(join(vendors, "stale"), "old compiler environment");
	run("record");
	writeFileSync(join(repositoryRoot, WINDOWS_ENVIRONMENT_INPUT), "changed MSVC environment selection\n");
	const next = run("prepare");
	assert.equal(next.reason, "fingerprint-changed");
	assert.notEqual(next.fingerprint, first.fingerprint);
	assert.equal(existsSync(join(vendors, "stale")), false);
});

test("Windows disk evidence measures logical file bytes without traversing child junctions", (t) => {
	const { root, mounts, run } = fixture(t, "win32");
	const outside = join(root, "outside");
	mkdirSync(outside);
	writeFileSync(join(outside, "excluded"), Buffer.alloc(8192, 0x5a));
	for (const { path } of mounts) {
		writeFileSync(join(path, "first"), Buffer.alloc(1024, 0x5a));
		mkdirSync(join(path, "nested"));
		writeFileSync(join(path, "nested/second"), Buffer.alloc(2048, 0x5a));
		directoryLink(outside, join(path, "excluded-link"));
	}
	const report = run("prepare");
	assert.equal(report.diskUsage.phase, "before-prepare");
	assert.match(report.diskUsage.unit, /^logical bytes/);
	assert.equal(report.diskUsage.paths.length, 6);
	for (const usage of report.diskUsage.paths) assert.equal(usage.bytes, 3072, usage.name);
	assert.equal(readFileSync(join(outside, "excluded")).length, 8192);
});
