import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createWindowsTestSigner, isPortableExecutable, runWindowsSigningPowerShell, windowsSigningTargets } from "./windows-signing-test.mjs";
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
