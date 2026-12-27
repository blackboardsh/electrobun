import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { runWindowsSigningPowerShell, verifyWindowsSigningGroups, verifyWindowsTamperRejected } from "./windows-signing-test.mjs";

test("only opted-in Actions verification uses native PowerShell 7, without retrying failed checks", () => {
	const environment = {
		GITHUB_ACTIONS: "true", ELECTROBUN_WINDOWS_SIGNING_PWSH: "1", PsModulePath: "inherited",
		ProgramW6432: "C:\\Program Files", ProgramFiles: "C:\\Program Files (x86)",
	};
	const pwsh = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
	const calls = [];
	const script = "Write-Output '雪'";
	const run = (verification, changes = {}, result = { status: 0, stdout: "雪\r\n" }) =>
		runWindowsSigningPowerShell(script, {
			verification, environment: { ...environment, ...changes },
			spawn(exe, args, { env }) {
				calls.push(exe);
				assert.deepEqual(args.slice(0, 3), ["-NoProfile", "-NonInteractive", "-EncodedCommand"]);
				assert.ok(Buffer.from(args[3], "base64").toString("utf16le").endsWith(script));
				assert.ok(!Object.keys(env).some(key => key.toLowerCase() === "psmodulepath"));
				return result;
			},
		});
	assert.equal(run(true), "雪");
	run(true, { ProgramW6432: undefined, ProgramFiles: "C:\\Program Files" });
	run(false);
	run(true, { GITHUB_ACTIONS: undefined });
	run(true, { ELECTROBUN_WINDOWS_SIGNING_PWSH: undefined });
	assert.deepEqual(calls, [pwsh, pwsh, "powershell.exe", "powershell.exe", "powershell.exe"]);
	calls.length = 0;
	assert.throws(() => run(true, { ProgramW6432: "relative" }), /Program Files/);
	assert.throws(() => run(true, {}, { error: new Error("missing shell") }), /missing shell/);
	assert.throws(() => run(true, {}, { status: 1, stderr: "Wrong publisher" }), /Wrong publisher/);
	assert.deepEqual(calls, [pwsh, pwsh]);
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
