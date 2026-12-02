#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, createPrivateKey, randomBytes } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const VERSION = "2.0.8";
const REQUIRED = [
	"MACOS_CERTIFICATE", "MACOS_CERTIFICATE_PWD", "ELECTROBUN_DEVELOPER_ID",
	"ELECTROBUN_APPLEAPIISSUER", "ELECTROBUN_APPLEAPIKEY", "ELECTROBUN_APPLEAPIKEY_P8",
];

export function requireCredentials(env) {
	const missing = REQUIRED.filter((name) => !env[name]?.trim());
	if (missing.length) throw new Error(`Missing GitHub Actions secrets: ${missing.join(", ")}. Apple-ID credentials cannot validate issue #287.`);
}

export function buildEnvironment(env, keyPath) {
	const result = { ...env };
	for (const name of Object.keys(result)) {
		if (name.startsWith("ELECTROBUN_APPLEID") || name.startsWith("MACOS_CERTIFICATE") ||
			name.startsWith("HUTCH_ELECTROBUN_DEVKIT") || name === "ELECTROBUN_TEAMID" ||
			name === "ELECTROBUN_APPLEAPIKEY_P8" || name === "ELECTROBUN_SKIP_NOTARIZATION") delete result[name];
	}
	result.ELECTROBUN_APPLEAPIKEYPATH = keyPath;
	result.HUTCH_NO_UPDATE_CHECK = "1";
	return result;
}

export function redact(text, secrets) {
	let result = String(text).replace(/-----BEGIN [^-]*PRIVATE KEY-----[\s\S]*?-----END [^-]*PRIVATE KEY-----/g, "[REDACTED PRIVATE KEY]");
	for (const value of secrets.filter(Boolean).sort((a, b) => b.length - a.length)) result = result.split(value).join("[REDACTED]");
	return result;
}

function main() {
	const root = join(process.env.RUNNER_TEMP || tmpdir(), "electrobun-api-key-notarization");
	const evidence = join(root, "evidence");
	mkdirSync(evidence, { recursive: true });
	const report = { issue: 287, electrobun: VERSION, authentication: "App Store Connect API key", platform: `${process.platform}-${process.arch}`, startedAt: new Date().toISOString(), checks: [], passed: false };
	const secrets = REQUIRED.map((name) => process.env[name]).filter(Boolean);
	let privateDir, keychainPath, originalKeychains;
	let childEnv = buildEnvironment(process.env, "");
	const clean = (text) => redact(text, secrets);
	function run(label, command, args, { env = childEnv, cwd = root, timeout = 120_000, required = true } = {}) {
		console.log(label);
		const result = spawnSync(command, args, { env, cwd, encoding: "utf8", timeout, maxBuffer: 16 * 1024 * 1024 });
		const output = clean(`${result.stdout || ""}${result.stderr || ""}`);
		appendFileSync(join(evidence, "commands.log"), `\n${label}\n${output}\n`);
		if (output) process.stdout.write(output);
		if (required && (result.error || result.status !== 0)) throw new Error(`${label} failed (${result.error ? clean(result.error.message) : `exit ${result.status}`})`);
		return result;
	}
	try {
		assert.equal(process.platform, "darwin", "This test requires macOS");
		requireCredentials(process.env);
		assert.equal(createPrivateKey(process.env.ELECTROBUN_APPLEAPIKEY_P8).asymmetricKeyType, "ec", "Expected an App Store Connect EC private key");
		report.checks.push("API key, issuer, key ID and signing certificate supplied");
		privateDir = mkdtempSync(join(process.env.RUNNER_TEMP || tmpdir(), "electrobun-notary-private-"));
		const certificate = join(privateDir, "certificate.p12"), keyPath = join(privateDir, "AuthKey.p8");
		writeFileSync(certificate, Buffer.from(process.env.MACOS_CERTIFICATE, "base64"), { mode: 0o600 });
		writeFileSync(keyPath, process.env.ELECTROBUN_APPLEAPIKEY_P8, { mode: 0o600 });
		childEnv = buildEnvironment(process.env, keyPath);
		const keychainPassword = randomBytes(32).toString("hex");
		secrets.push(keychainPassword);
		keychainPath = join(privateDir, "signing.keychain-db");
		originalKeychains = run("Read keychain search list", "/usr/bin/security", ["list-keychains", "-d", "user"]).stdout.trim().split(/\r?\n/).filter(Boolean).map((line) => JSON.parse(line.trim()));
		run("Create temporary signing keychain", "/usr/bin/security", ["create-keychain", "-p", keychainPassword, keychainPath]);
		run("Add temporary signing keychain", "/usr/bin/security", ["list-keychains", "-d", "user", "-s", keychainPath, ...originalKeychains]);
		run("Unlock temporary signing keychain", "/usr/bin/security", ["unlock-keychain", "-p", keychainPassword, keychainPath]);
		run("Import Developer ID certificate", "/usr/bin/security", ["import", certificate, "-k", keychainPath, "-P", process.env.MACOS_CERTIFICATE_PWD, "-T", "/usr/bin/codesign", "-T", "/usr/bin/productbuild"]);
		run("Permit codesign access", "/usr/bin/security", ["set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", keychainPassword, keychainPath]);
		run("Keep temporary keychain unlocked", "/usr/bin/security", ["set-keychain-settings", "-lut", "3600", keychainPath]);
		const identities = run("Verify signing identity", "/usr/bin/security", ["find-identity", "-v", "-p", "codesigning", keychainPath]).stdout;
		assert(identities.includes(process.env.ELECTROBUN_DEVELOPER_ID), "Configured signing identity was not imported");
		rmSync(certificate);
		const project = join(root, "project");
		assert(!existsSync(project), "Refusing to reuse a previous fixture");
		mkdirSync(join(project, "src"), { recursive: true });
		const token = `${process.env.GITHUB_RUN_ID || Date.now()}-${process.env.GITHUB_RUN_ATTEMPT || "1"}`;
		const name = `ElectrobunApiKeyCheck-${token}`;
		report.appName = name;
		writeFileSync(join(project, "package.json"), JSON.stringify({ name: "electrobun-api-key-check", private: true, type: "module" }));
		writeFileSync(join(project, "hutch.config.ts"), `export default { electrobun: { version: ${JSON.stringify(VERSION)} } };\n`);
		writeFileSync(join(project, "electrobun.config.ts"), `export default ${JSON.stringify({
			app: { name, identifier: `dev.electrobun.verify287.${token}`, version: "0.0.1" },
			runtime: { exitOnLastWindowClosed: false, activateOnLaunch: false },
			build: { mainProcess: "bun", bun: { entrypoint: "src/main.ts" }, mac: { codesign: true, notarize: true, createDmg: true, bundleCEF: false, bundleWGPU: false } },
		}, null, 2)};\n`);
		writeFileSync(join(project, "src", "main.ts"), 'import { Utils } from "electrobun/main";\nsetTimeout(() => Utils.quit(), 100);\n');
		run("Build and notarize with published Electrobun 2.0.8", "npx", ["--yes", `electrobun@${VERSION}`, "build", "--env=stable"], { cwd: project, timeout: 22 * 60_000 });
		report.checks.push("Published 2.0.8 stable build completes with API-key credentials and no Apple-ID fallback");
		const buildRoot = join(project, "build", `stable-macos-${process.arch}`);
		const app = join(buildRoot, `${name}.app`);
		assert(existsSync(app), "Signed app bundle missing");
		run("Verify app signature", "/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", app]);
		run("Verify app notarization ticket", "/usr/bin/xcrun", ["stapler", "validate", app]);
		run("Verify Gatekeeper accepts app", "/usr/sbin/spctl", ["--assess", "--type", "execute", "--verbose=2", app]);
		report.checks.push("Signed app passes codesign, stapler and Gatekeeper");
		const artifacts = join(project, "artifacts");
		const dmgs = readdirSync(artifacts).filter((file) => file.endsWith(".dmg"));
		assert.equal(dmgs.length, 1, "Expected one signed DMG");
		const dmg = join(artifacts, dmgs[0]);
		run("Verify DMG signature", "/usr/bin/codesign", ["--verify", "--strict", "--verbose=2", dmg]);
		run("Verify DMG notarization ticket", "/usr/bin/xcrun", ["stapler", "validate", dmg]);
		report.dmg = { file: dmgs[0], sha256: createHash("sha256").update(readFileSync(dmg)).digest("hex") };
		report.checks.push("Signed DMG passes codesign and stapler");
		report.passed = true;
	} catch (error) {
		report.error = clean(error.message);
		console.error(`::error::${report.error.replace(/[\r\n]/g, " ")}`);
		process.exitCode = 1;
	} finally {
		if (originalKeychains) run("Restore keychain search list", "/usr/bin/security", ["list-keychains", "-d", "user", "-s", ...originalKeychains], { required: false });
		if (keychainPath) run("Delete temporary signing keychain", "/usr/bin/security", ["delete-keychain", keychainPath], { required: false });
		if (privateDir) rmSync(privateDir, { recursive: true, force: true });
		report.finishedAt = new Date().toISOString();
		writeFileSync(join(evidence, "report.json"), JSON.stringify(report, null, 2) + "\n");
		if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `## Electrobun #287 — API-key notarization\n\n${report.passed ? "Passed" : "Not validated"}: published ${VERSION}.\n\n${report.checks.map((check) => `- ${check}`).join("\n")}\n${report.error ? `\n${report.error}\n` : ""}`);
	}
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
