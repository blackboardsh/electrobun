import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createWindowsTestSigner, isPortableExecutable, runWindowsSigningPowerShell, verifyWindowsSigningGroups, verifyWindowsTamperRejected, windowsSigningTargets } from "./windows-signing-test.mjs";
import { verifyWindowsCodeSigning } from "./verify-windows-code-signing.mjs";

test("PE detection finds extensionless managers and rejects misleading extensions and truncated headers", t => {
	const root = mkdtempSync(join(tmpdir(), "electrobun-pe-test-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	mkdirSync(join(root, "Resources"));
	const pe = Buffer.alloc(128);
	pe.writeUInt16LE(0x5a4d, 0);
	pe.writeUInt32LE(80, 0x3c);
	pe.writeUInt32LE(0x00004550, 80);
	const manager = join(root, "Resources", "uninstall");
	writeFileSync(manager, pe);
	writeFileSync(join(root, "native.node"), pe);
	writeFileSync(join(root, "fake.exe"), "This is not an executable.");
	writeFileSync(join(root, "truncated.dll"), pe.subarray(0, 82));
	assert.equal(isPortableExecutable(manager), true);
	assert.deepEqual(windowsSigningTargets(root), [manager, join(root, "native.node")].sort());
});

test("temporary certificate verifies exact publisher, rejects tampering, and removes only its own trust", {
	skip: process.platform !== "win32",
	timeout: 120_000,
}, t => {
	const root = mkdtempSync(join(tmpdir(), "electrobun-signing-test-"));
	let signer;
	t.after(() => {
		try { signer?.dispose(); }
		finally { rmSync(root, { recursive: true, force: true }); }
	});
	signer = createWindowsTestSigner(root);
	// PE Authenticode verification must work without adding publisher-store
	// trust, whose user-store writes are denied on hardened Windows ARM runners.
	assert.deepEqual(JSON.parse(readFileSync(signer.cleanupRecord, "utf8")).stores, ["LocalMachine\\Root", "CurrentUser\\My"]);
	runWindowsSigningPowerShell(`
foreach ($store in @('LocalMachine\\TrustedPublisher', 'CurrentUser\\TrustedPublisher')) {
  if (Test-Path -LiteralPath ('Cert:\\' + $store + '\\${signer.thumbprint}')) {
    throw ('Test certificate must not require publisher-store trust: ' + $store)
  }
}`);
	const executable = join(root, "fixture.exe");
	copyFileSync(join(process.env.SystemRoot || "C:\\Windows", "System32", "whoami.exe"), executable);
	// Break the copied system binary's catalog identity so PowerShell examines
	// our new embedded signature rather than the source's Microsoft catalog.
	const fixtureBytes = readFileSync(executable);
	fixtureBytes[2] ^= 1;
	writeFileSync(executable, fixtureBytes);
	assert.throws(() => verifyWindowsCodeSigning([executable], { requireTimestamp: false }), /Invalid .*signature/);
	const signed = spawnSync(signer.signtoolPath, ["sign", "/fd", "SHA256", "/sha1", signer.thumbprint, executable],
		{ encoding: "utf8", windowsHide: true, timeout: 60_000 });
	assert.equal(signed.status, 0, `${signed.stdout}\n${signed.stderr}`);
	const extensionless = join(root, "uninstall");
	copyFileSync(executable, extensionless);
	signer.verify([executable, extensionless], "helper smoke");
	const unrelatedSigner = createWindowsTestSigner(root);
	try {
		assert.throws(() => unrelatedSigner.verify([executable], "wrong publisher"), /Wrong or invalid publisher/);
	} finally { unrelatedSigner.dispose(); }
	// Removing the other test identity must leave this run's identity intact.
	signer.verify([executable], "identity isolation");
	assert.equal(verifyWindowsCodeSigning([executable, extensionless], { requireTimestamp: false }).length, 2);
	assert.throws(() => verifyWindowsCodeSigning([executable]), /untimestamped/);
	signer.verifyTamperRejected(executable);
	signer.dispose();
	assert.equal(existsSync(signer.cleanupRecord), false, "trust cleanup record remains after successful disposal");
	// Disposing twice must be harmless and cannot accidentally remove a newly
	// selected certificate from a store.
	signer.dispose();
});

test("positive signing groups use one tool pass and check the same files for the exact publisher", t => {
	const root = mkdtempSync(join(tmpdir(), "electrobun signing '雪-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const directory = join(root, "staging");
	mkdirSync(directory);
	const signer = { directory, signtoolPath: "fixture.exe", thumbprint: "A".repeat(40) };
	const groups = ["outer", "payload"].map(label => {
		mkdirSync(join(root, label));
		const files = ["setup.exe", "uninstall", "native.node", "api.DLL"].map(file => join(root, label, file));
		for (const path of files) writeFileSync(path, path);
		return { label, files };
	});
	const originals = groups.flatMap(group => group.files);
	const calls = [], logs = [];
	const tools = {
		spawn(tool, args) {
			assert.equal(tool, signer.signtoolPath);
			assert.deepEqual(args.slice(0, 3), ["verify", "/pa", "/all"]);
			calls.push(args.slice(3));
			return { status: 0 };
		},
		powerShell(script) {
			const manifest = join(directory, readdirSync(directory)[0], "targets.json");
			const entries = JSON.parse(readFileSync(manifest, "utf8"));
			assert.ok(script.includes(manifest.replaceAll("'", "''")));
			assert.ok(script.includes("Get-AuthenticodeSignature -LiteralPath $entry.target"));
			assert.ok(script.includes(`$signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne '${signer.thumbprint}'`));
			assert.deepEqual(entries.map(entry => entry.path), originals);
			assert.deepEqual(entries.map(entry => entry.target), calls.flat());
			for (const { label, path, target } of entries) {
				assert.equal(readFileSync(target, "utf8"), path);
				assert.ok(path.startsWith(join(root, label)));
				assert.equal(path === target, /\.(exe|dll)$/i.test(path));
			}
			return String(entries.length);
		},
		log: line => logs.push(line),
	};
	verifyWindowsSigningGroups(groups, signer, tools);
	assert.equal(calls.length, 1);
	assert.deepEqual(logs, groups.map(({ label }) => `[windows-signing] verified 4 PE files: ${label}`));
	assert.deepEqual(readdirSync(directory), []);
	logs.length = 0;
	for (const [overrides, error] of [
		[{ spawn: () => ({ status: 1, stderr: "invalid signature" }) }, /payload: .*uninstall .*checked as .*\.exe[\s\S]+invalid signature/],
		[{ powerShell: () => { throw new Error("Wrong or invalid publisher for payload"); } }, /Wrong or invalid publisher for payload/],
		[{ powerShell: () => "7" }, /Incomplete Authenticode/],
	]) {
		assert.throws(() => verifyWindowsSigningGroups(groups, signer, { ...tools, ...overrides }), error);
		assert.deepEqual(readdirSync(directory), []);
		assert.deepEqual(logs, []);
	}
	assert.throws(() => verifyWindowsSigningGroups([...groups, { label: "missing", files: [] }], signer, tools), /missing: no PE/);
});

test("long signing batches split before the Windows command-line limit without losing paths", t => {
	const directory = mkdtempSync(join(tmpdir(), "electrobun-signing-length-"));
	t.after(() => rmSync(directory, { recursive: true, force: true }));
	const files = Array.from({ length: 400 }, (_, i) => join(directory, "long path ".repeat(10), i + ".exe"));
	const batches = [];
	verifyWindowsSigningGroups([{ files, label: "long" }], { directory, signtoolPath: "fixture.exe", thumbprint: "A".repeat(40) }, {
		spawn(tool, args) {
			assert.ok([tool, ...args].map(path => '"' + path + '"').join(" ").length < 32767);
			batches.push(args.slice(3));
			return { status: 0 };
		},
		powerShell: () => String(files.length),
		log() {},
	});
	assert.ok(batches.length > 1);
	assert.deepEqual(batches.flat(), files);
});

test("invalid target budgets and later batch failures cannot report partial signing success", t => {
	const directory = mkdtempSync(join(tmpdir(), "electrobun-signing-errors-"));
	t.after(() => rmSync(directory, { recursive: true, force: true }));
	const signer = { directory, signtoolPath: "fixture.exe", thumbprint: "A".repeat(40) };
	const groups = ["outer", "archive", "installer"].map(label => ({ label, files: [label + "x".repeat(16000) + ".exe"] }));
	const never = () => assert.fail("verification must stop on first failure");
	assert.throws(() => verifyWindowsSigningGroups([...groups, { label: "oversized", files: ["x".repeat(30000) + ".exe"] }],
		signer, { spawn: never, powerShell: never, log: never }), /oversized: SignTool target exceeds/);
	for (const result of [{ status: 1 }, { status: 2 }, { status: null, signal: "SIGTERM" },
		{ status: null, error: new Error("spawn failed") }]) {
		let calls = 0;
		assert.throws(() => verifyWindowsSigningGroups(groups, signer, {
			spawn: () => ++calls === 1 ? { status: 0 } : result,
			powerShell: never, log: never,
		}), /Authenticode verification failed .*\narchive:/);
		assert.equal(calls, 2);
		assert.deepEqual(readdirSync(directory), []);
	}
});

test("tamper probe requires SignTool rejection and an independent PowerShell hash mismatch", t => {
	const directory = mkdtempSync(join(tmpdir(), "electrobun-tamper-"));
	t.after(() => rmSync(directory, { recursive: true, force: true }));
	const signer = { directory, signtoolPath: "fixture.exe" };
	const original = join(directory, "setup.exe");
	const bytes = Buffer.from([77, 90, 0, 0, 0]);
	writeFileSync(original, bytes);
	const probe = (result, powerShell) => verifyWindowsTamperRejected(original, signer, {
		spawn(tool, args) {
			assert.equal(tool, signer.signtoolPath);
			assert.deepEqual(args, ["verify", "/pa", join(directory, "tampered.exe")]);
			assert.deepEqual(readFileSync(args[2]), Buffer.from([77, 90, 0, 1, 0]));
			return result;
		},
		powerShell,
	});
	for (const result of [{ status: 0 }, { status: 2 }, { status: null }, { status: 1, signal: "SIGTERM" },
		{ status: 1, error: new Error("spawn failed") }]) {
		assert.throws(() => probe(result, () => assert.fail("unexpected PowerShell call")), /Expected SignTool rejection|spawn failed/);
		assert.deepEqual(readdirSync(directory), ["setup.exe"]);
	}
	assert.throws(() => probe({ status: 1 }, () => { throw new Error("not HashMismatch"); }), /not HashMismatch/);
	let checked = false;
	probe({ status: 1, signal: null }, script => {
		assert.match(script, /Get-AuthenticodeSignature -LiteralPath .*tampered\.exe'\).Status -ne 'HashMismatch'/);
		checked = true;
	});
	assert.ok(checked);
	assert.deepEqual(readFileSync(original), bytes);
	assert.deepEqual(readdirSync(directory), ["setup.exe"]);
});
