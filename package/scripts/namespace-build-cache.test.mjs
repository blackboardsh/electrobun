import assert from "node:assert/strict";
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { METADATA_FILENAME, VENDOR_INPUTS, runCacheCommand } from "./namespace-build-cache.mjs";

function fixture(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-namespace-cache-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	for (const path of VENDOR_INPUTS) {
		mkdirSync(dirname(join(root, path)), { recursive: true });
		writeFileSync(join(root, path), `pinned input: ${path}\n`);
	}
	const vendors = join(root, "package/vendors");
	mkdirSync(vendors);
	const environment = {
		ELECTROBUN_CACHE_JOB: "build", GITHUB_REF: "refs/tags/v2.0.9-beta.3",
		GITHUB_SHA: "a".repeat(40), GITHUB_RUN_ID: "100", GITHUB_RUN_ATTEMPT: "1",
		RUNNER_TEMP: join(root, "temp"),
	};
	const identity = { arch: "x64", osRelease: "Ubuntu 24.04", gcc: "gcc 13", gxx: "g++ 13", cmake: "cmake 3.28" };
	const options = { repositoryRoot: root, environment, identity, homeDirectory: join(root, "home"), log() {} };
	const run = (command) => runCacheCommand(command, options);
	return { root, vendors, environment, identity, options, run };
}

test("missing metadata removes stale children but preserves the mounted root and external symlink targets", (t) => {
	const { root, vendors, run } = fixture(t);
	const inode = lstatSync(vendors).ino;
	mkdirSync(join(vendors, "cef"));
	writeFileSync(join(vendors, "cef", "stale"), "stale CEF");
	const outside = join(root, "outside");
	mkdirSync(outside);
	writeFileSync(join(outside, "keep"), "not cache data");
	symlinkSync(outside, join(vendors, "child-link"), process.platform === "win32" ? "junction" : "dir");
	const zigCaches = [join(root, "home/.cache/zig"), join(root, "package/src/core/.zig-cache")];
	for (const path of zigCaches) {
		mkdirSync(path, { recursive: true });
		writeFileSync(join(path, "keep"), "compiler-managed cache");
	}
	const report = run("prepare");
	assert.equal(report.status, "cold");
	assert.equal(report.cacheStateScope, "vendors");
	assert.equal(report.reason, "missing-metadata");
	assert.equal(lstatSync(vendors).ino, inode);
	assert.deepEqual(readdirSync(vendors), [METADATA_FILENAME]);
	assert.equal(readFileSync(join(outside, "keep"), "utf8"), "not cache data");
	for (const path of zigCaches) assert.equal(readFileSync(join(path, "keep"), "utf8"), "compiler-managed cache");
});

test("successful cache reuses across tags and records bounded previous/current provenance and reports", (t) => {
	const { root, vendors, environment, run } = fixture(t);
	const cold = run("prepare");
	writeFileSync(join(vendors, "cached-binary"), "binary");
	run("record");
	environment.GITHUB_REF = "refs/tags/v2.0.9-beta.4";
	environment.GITHUB_SHA = "b".repeat(40);
	environment.GITHUB_RUN_ID = "101";
	// App versions and job families do not determine vendor compatibility.
	writeFileSync(join(root, "package/package.json"), '{"version":"2.0.9-beta.4"}');
	environment.ELECTROBUN_CACHE_JOB = "vm";
	const warm = run("prepare");
	assert.equal(warm.status, "reused");
	assert.equal(warm.fingerprint, cold.fingerprint);
	assert.equal(warm.previousSuccess.ref, "refs/tags/v2.0.9-beta.3");
	assert.equal(warm.previousSuccess.jobFamily, "build");
	assert.equal(warm.current.ref, "refs/tags/v2.0.9-beta.4");
	assert.equal(warm.current.jobFamily, "vm");
	assert.equal(readFileSync(join(vendors, "cached-binary"), "utf8"), "binary");
	const completed = run("record");
	for (const [command, report] of [["prepare", warm], ["record", completed]]) {
		assert.deepEqual(JSON.parse(readFileSync(join(environment.RUNNER_TEMP, "electrobun-namespace-cache", `${command}.json`))), report);
		assert.equal(report.diskUsage.paths.length, 6);
		assert.ok(report.diskUsage.paths.every(({ bytes }) => bytes === null || (Number.isSafeInteger(bytes) && bytes >= 0)));
	}
	const metadata = JSON.parse(readFileSync(join(vendors, METADATA_FILENAME)));
	assert.equal(metadata.status, "complete");
	assert.equal(metadata.lastSuccess.ref, environment.GITHUB_REF);
});

for (const change of ["source", "compiler", "architecture", "os-image"]) {
	test(`${change} change invalidates compatible-looking vendor contents`, (t) => {
		const { root, vendors, identity, run } = fixture(t);
		const original = run("prepare");
		run("record");
		writeFileSync(join(vendors, "stale-binary"), "old build");
		if (change === "source") writeFileSync(join(root, "package/build.ts"), "changed CEF build flags");
		if (change === "compiler") identity.gxx = "g++ 14";
		if (change === "architecture") identity.arch = "arm64";
		if (change === "os-image") identity.osRelease = "Ubuntu 26.04";
		const next = run("prepare");
		assert.equal(next.reason, "fingerprint-changed");
		assert.notEqual(next.fingerprint, original.fingerprint);
		assert.equal(existsSync(join(vendors, "stale-binary")), false);
	});
}

test("malformed or oversized metadata never validates cached outputs", (t) => {
	const { vendors, run } = fixture(t);
	for (const contents of ["not JSON", JSON.stringify({ schema: 1 }), "x".repeat(17 * 1024)]) {
		writeFileSync(join(vendors, METADATA_FILENAME), contents);
		writeFileSync(join(vendors, "untrusted"), "old build");
		assert.equal(run("prepare").reason, "malformed-metadata");
		assert.equal(existsSync(join(vendors, "untrusted")), false);
	}
});

test("Namespace mount-hit information cannot validate missing metadata", (t) => {
	const { environment, run } = fixture(t);
	environment.ELECTROBUN_CACHE_MOUNT_HIT = "true";
	const report = run("prepare");
	assert.equal(report.mountHit, true);
	assert.equal(report.status, "cold");
	assert.equal(report.reason, "missing-metadata");
});

test("a failed job cannot leave an old successful marker validating partial cache changes", (t) => {
	const { vendors, environment, run } = fixture(t);
	run("prepare");
	run("record");
	environment.GITHUB_RUN_ID = "101";
	assert.equal(run("prepare").status, "reused");
	writeFileSync(join(vendors, "partial"), "incomplete download");
	// No record: this job failed after prepare and its snapshot was retained.
	environment.GITHUB_RUN_ID = "102";
	assert.equal(run("prepare").reason, "incomplete-previous-job");
	assert.equal(existsSync(join(vendors, "partial")), false);
});

test("record refuses an unprepared cache, changed fingerprint, or a different job", (t) => {
	const { identity, environment, run } = fixture(t);
	assert.throws(() => run("record"), /matching preparation/);
	run("prepare");
	identity.cmake = "cmake 4";
	assert.throws(() => run("record"), /matching preparation/);
	identity.cmake = "cmake 3.28";
	environment.GITHUB_RUN_ID = "101";
	assert.throws(() => run("record"), /matching preparation/);
});

test("provenance logs only bounded selected fields and honors an explicit checkout ref", (t) => {
	const { environment, options, run } = fixture(t);
	const logs = [];
	options.log = (line) => logs.push(line);
	environment.ELECTROBUN_CACHE_REF = `refs/tags/${"x".repeat(400)}\n::warning::injected`;
	environment.SUPER_SECRET = "must-not-log-this";
	const report = run("prepare");
	assert.equal(report.current.ref.length, 256);
	assert.equal(logs.length, 1);
	assert.equal(logs[0].includes("must-not-log-this"), false);
	assert.equal(logs[0].includes("\n"), false);
	assert.deepEqual(JSON.parse(logs[0]).current, report.current);
});
