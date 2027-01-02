#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { appendFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { basename, dirname, join, parse, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { npmInvocation, validateRunnerPlatform } from "../npm/scripts/accept-published-bootstrap.mjs";
import { BUN_VERSION } from "../package/src/shared/bun-version.ts";
import { parseStrictSemVer } from "../package/src/shared/strict-semver.js";
import { systemTarBinary } from "../package/scripts/windows-tar.mjs";
import { parseHutchPragma, pinPublishedTemplateConfig, releaseChannel } from "./publish-templates.mjs";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const publicBase = "https://electrobun-artifacts.blackboard.sh/electrobun/templates";
export const requiredChecks = ["sql", "sqlite", "hashing", "rpc-request", "webview", "rpc-roundtrip"];

export function validateCatalog(catalog, version, pins) {
	assert.equal(catalog.schema, 1);
	assert.equal(catalog.kind, "electrobun-template-channel");
	assert.equal(catalog.version, version, "public template channel must match the release under test");
	assert.equal(catalog.channel, releaseChannel(version));
	assert.deepEqual(catalog.tools, pins);
	assert.ok(catalog.templates.some(t => t.id === "hello-world"), "published hello-world missing");
}

export function validateReport(report, token) {
	assert.equal(report.token, token, "stale or unrelated app report");
	assert.equal(report.ok, true, report.error ?? "app failed");
	assert.equal(report.runtime, "bun", "acceptance fixture must run with Bun");
	assert.ok(typeof report.runtimeVersion === "string" && report.runtimeVersion.length > 0, "Bun runtime version missing");
	assert.equal(report.runtimeVersion, BUN_VERSION, "published app must use the release's pinned Bun version");
	for (const check of requiredChecks) assert.ok(report.checks?.includes(check), `missing ${check}`);
}

export function acceptanceEnvironment(base, work, hutchSource = "production-installer") {
	const env = Object.fromEntries(Object.entries(base).filter(([key]) =>
		!/^(HUTCH_|COTTONTAIL_|ELECTROBUN_|DASH_RELEASE_|DASH_COTTONTAIL(?:_SELECTOR)?$|DASH_USE_LOCAL_COTTONTAIL$|DASH_LOCAL_COTTONTAIL_ROOT$|DASH_ARTIFACTS_BASE_URL$|DASH_HOME$|NPM_CONFIG_|NPM_TOKEN$|NODE_AUTH_TOKEN$|NODE_PATH$|NODE_OPTIONS$)/i.test(key)));
	return { ...env, HUTCH_HOME: join(work, "hutch-home"), HUTCH_NO_UPDATE_CHECK: "1", HUTCH_RUNTIME: "bun",
		...(hutchSource === "production-installer" ? { HUTCH_ACTIVE_CHANNEL: "production" } : {}),
		npm_config_cache: join(work, "npm-cache"), npm_config_userconfig: join(work, "empty.npmrc"),
		npm_config_registry: "https://registry.npmjs.org", CI: "1" };
}

export function validateHutchSource(source, version, pins) {
	assert.ok(["npm", "production-installer"].includes(source), "Hutch source must be npm or production-installer");
	if (source === "production-installer") {
		for (const [name, value] of Object.entries({ electrobun: version, ...pins })) {
			assert.equal(releaseChannel(value), "stable", `production installer acceptance requires stable ${name}`);
		}
	}
}

export async function withAcceptanceScratch(action, temporaryDirectory = tmpdir()) {
	const scratch = mkdtempSync(join(temporaryDirectory, "electrobun-template-acceptance-"));
	try {
		// Stop parent config discovery, including stray configs in shared temp.
		// This boundary contains no pragma or product pin: installation and init
		// still use the public production defaults.
		writeFileSync(join(scratch, "hutch.config.ts"), "export default {};\n");
		writeFileSync(join(scratch, "empty.npmrc"), "");
		return await action(scratch);
	} finally {
		try { rmSync(scratch, { recursive: true, force: true, maxRetries: 6, retryDelay: 500 }); }
		catch (error) { console.warn(`[template-acceptance] could not remove temporary directory ${scratch}: ${error.message}`); }
	}
}

// Exercise exactly the public installation route, without choosing a release
// version or overriding the default production channel. Keep it isolated from
// the runner's existing Hutch installation and shell configuration.
export async function installProductionHutch({ scratch, env, work, expectedVersion, platform = process.platform },
	{ fetchInstaller = fetch, runInstaller = run } = {}) {
	const windows = platform === "win32";
	const script = join(scratch, windows ? "hutch-install.ps1" : "hutch-install.sh");
	const url = `https://hutch.blackboard.sh/hutch/install.${windows ? "ps1" : "sh"}`;
	console.log(`[template-acceptance] install production Hutch from ${url}`);
	const response = await fetchInstaller(url, { cache: "no-store", signal: AbortSignal.timeout(30_000) });
	assert.equal(response.ok, true, `public Hutch installer HTTP ${response.status}`);
	writeFileSync(script, await response.text());
	const args = windows
		? ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, "-NoModifyPath"]
		: [script, "--no-modify-path"];
	await runInstaller(windows ? "powershell.exe" : "sh", args,
		{ cwd: scratch, env, log: join(work, "hutch-install.log") });
	const hutch = join(env.HUTCH_HOME, "bin", windows ? "hutch.exe" : "hutch");
	assert.ok(existsSync(hutch), "public Hutch installer did not create the production launcher");
	const neutralCwd = parse(resolve(scratch)).root;
	const version = await runInstaller(hutch, ["--version"],
		{ cwd: neutralCwd, env: { ...env, PWD: neutralCwd }, log: join(work, "hutch-version.log") });
	assert.equal(version.trim(), expectedVersion,
		"production installer must install the release's exact Hutch version before reading a project pragma");
	return hutch;
}

const stoppedChildren = new WeakSet();
function stopTree(child) {
	if (!child.pid || stoppedChildren.has(child)) return;
	stoppedChildren.add(child);
	if (process.platform === "win32") spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore" });
	else {
		try { process.kill(-child.pid, "SIGKILL"); }
		catch (error) {
			// macOS can return EPERM for an already-reaped process group.
			if (error.code !== "ESRCH" && !(error.code === "EPERM" && (child.exitCode !== null || child.signalCode !== null))) throw error;
		}
	}
}

// Own each command's process tree, enforce a deadline, and retain per-stage logs.
// Hello-world is intentionally left unchanged: observe its startup marker and
// require it to remain alive briefly before stopping it. The fixture must exit 0.
export async function run(command, args, { cwd, env, log, timeout = 600_000, startupMarker, stdoutOnly = false } = {}) {
	let output = "", stdout = "", observed = false, expired = false;
	if (log) writeFileSync(log, "");
	const child = spawn(command, args, { cwd, env, detached: process.platform !== "win32", stdio: ["ignore", "pipe", "pipe"] });
	let settled;
	const done = new Promise((resolveDone, reject) => {
		settled = resolveDone;
		child.once("error", reject);
		// Machine-readable output is complete only after both pipes close.
		child.once("close", (code, signal) => resolveDone({ code, signal }));
	});
	let readyTimer;
	const consume = chunk => {
		output = (output + chunk.toString()).slice(-2_000_000);
		if (log) appendFileSync(log, chunk);
		if (startupMarker && !readyTimer && output.includes(startupMarker)) {
			readyTimer = setTimeout(() => { observed = true; stopTree(child); }, 3000);
		}
	};
	child.stdout.on("data", chunk => {
		if (stdoutOnly) stdout = (stdout + chunk.toString()).slice(-2_000_000);
		consume(chunk);
	});
	child.stderr.on("data", consume);
	const timer = setTimeout(() => { expired = true; stopTree(child); settled({ code: null, signal: "deadline" }); }, timeout);
	try {
		const result = await done;
		if (expired || (startupMarker ? !observed : result.code !== 0)) {
			throw new Error(`${command} ${args.join(" ")} ${expired ? "timed out" : `failed (${result.code}/${result.signal})`}\n${output.slice(-6000)}`);
		}
		return stdoutOnly ? stdout : output;
	} finally {
		clearTimeout(timer); clearTimeout(readyTimer); stopTree(child);
	}
}

export function createAcceptanceCommands({ hutch, npmCli, resolver, env, scratch, work }, runCommand = run) {
	const invoke = (command, label, args, environment, cwd = scratch, extra = {}, options = {}) => {
		console.log(`[template-acceptance] ${label}`);
		return runCommand(command, args, { cwd, env: { ...environment, ...extra }, log: join(work, `${label}.log`), ...options });
	};
	return {
		invokeHutch(label, args, cwd, extra, options) {
			assert.ok(hutch, "public init must succeed before resolving Hutch for acceptance commands");
			// A resolver fallback can return the global launcher. Supply the same
			// exact defaults as the npm CLI when invoking that launcher directly.
			const environment = resolver ? resolver.environmentWithPairedDefaults(env) : env;
			return invoke(hutch, label, args, environment, cwd, extra, options);
		},
		async initPublicTemplate(args) {
			// Run the installed npm entry point so init must install global Hutch
			// itself, starting from the same unpinned environment as a new user.
			const output = npmCli
				? await invoke(process.execPath, "public-init", [npmCli, ...args], env)
				: await invoke(hutch, "public-init", ["electrobun", ...args], env);
			// Resolving the npm cache creates HUTCH_HOME/npm. Leave the home
			// untouched until the public CLI has installed and initialized it.
			if (resolver && !hutch) hutch = await resolver.resolveHutchBinary({ environment: env });
			return output;
		},
	};
}

function verifyProject(project, version, pins) {
	const config = readFileSync(join(project, "hutch.config.ts"), "utf8");
	assert.deepEqual(parseHutchPragma(config), pins);
	assert.ok(config.includes(`version: "${version}"`), "generated project has wrong Electrobun pin");
	const projection = JSON.parse(readFileSync(join(project, ".hutch/devkit/projection.json"), "utf8"));
	assert.equal(projection.product.version, version);
}

// Exercise the public Hutch path too. A fresh scene should omit the wrapper,
// then a rebuild in the same directory must restore it as soon as UI is added.
export async function checkSparkRebuild(project, invoke) {
	const view = join(project, "view.html");
	const original = readFileSync(view);
	try {
		for (const compact of [true, false]) {
			if (!compact) appendFileSync(view, "\n<button>Settings</button>\n");
			const log = await invoke(compact ? "spark-scene" : "spark-mixed", ["electrobun", "build", "--env=dev"], project);
			assert.match(log, compact ? /Spark treeshake: spark-compact\b/ : /Spark treeshake using the full runtime/);
			const files = readdirSync(join(project, "build"), { recursive: true }).map(file => basename(file));
			assert.equal(files.filter(name => /^spark(?:\.exe)?$/.test(name)).length, 1, "expected a single Spark executable");
			assert.ok(files.includes("main.wasm"), "development build must keep the guest");
			assert.equal(files.some(name => /^libNativeWrapper\.(dylib|so|dll)$/.test(name)), !compact, "wrong native wrapper selection");
		}
	} finally {
		writeFileSync(view, original);
	}
}

async function fixtureCatalog(work, version, pins, revision) {
	const id = "template-acceptance";
	const staging = join(work, "fixture-source");
	const project = join(staging, id);
	cpSync(join(root, "scripts/fixtures", id), project, { recursive: true });
	const config = join(project, "hutch.config.ts");
	writeFileSync(config, pinPublishedTemplateConfig(id, readFileSync(config, "utf8"), version));
	const archive = join(work, "fixture.tar.gz");
	await run(systemTarBinary(), ["-czf", archive, "-C", staging, id], { timeout: 60_000 });
	const bytes = readFileSync(archive);
	const sha256 = createHash("sha256").update(bytes).digest("hex");
	const artifactPath = `/artifacts/${sha256}.tar.gz`;
	let catalog;
	const server = createServer((request, response) => {
		if (request.url === `/channels/${releaseChannel(version)}.json`) {
			response.setHeader("Content-Type", "application/json"); response.end(JSON.stringify(catalog));
		} else if (request.url === artifactPath) response.end(bytes);
		else { response.statusCode = 404; response.end(); }
	});
	await new Promise((done, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", done); });
	const base = `http://127.0.0.1:${server.address().port}`;
	catalog = { schema: 1, kind: "electrobun-template-channel", channel: releaseChannel(version), version, revision,
		tools: pins, templates: [{ id, name: "CI acceptance", description: "Private CI fixture", mainProcess: "bun",
			archive: { url: `${base}${artifactPath}`, size: bytes.length, sha256 } }] };
	return { base, close: () => new Promise(done => server.close(done)) };
}

export async function acceptPublishedTemplate({ version, platform, output, "hutch-source": hutchSource = "npm" }) {
	assert.ok(parseStrictSemVer(version), "expected exact release version");
	validateRunnerPlatform(platform);
	const work = resolve(output);
	mkdirSync(work, { recursive: true });
	const pins = parseHutchPragma(readFileSync(join(root, "package/hutch.config.ts"), "utf8"));
	validateHutchSource(hutchSource, version, pins);
	return withAcceptanceScratch(scratch => acceptInScratch({ version, platform, work, hutchSource, pins, scratch }));
}

async function acceptInScratch({ version, platform, work, hutchSource, pins, scratch }) {
	const env = acceptanceEnvironment(process.env, scratch, hutchSource);
	const response = await fetch(`${publicBase}/channels/${releaseChannel(version)}.json`, { cache: "no-store", signal: AbortSignal.timeout(30_000) });
	assert.equal(response.ok, true, `catalog HTTP ${response.status}`);
	const catalog = await response.json(); validateCatalog(catalog, version, pins);
	writeFileSync(join(work, "catalog.json"), JSON.stringify(catalog, null, 2));
	let hutch, npmCli, resolver;
	if (hutchSource === "production-installer") {
		hutch = await installProductionHutch({ scratch, env, work, expectedVersion: pins.hutch });
	} else {
		const bootstrap = join(scratch, "bootstrap"); mkdirSync(bootstrap);
		writeFileSync(join(bootstrap, "package.json"), JSON.stringify({ private: true }));
		const npm = npmInvocation(["install", "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact", `electrobun@${version}`]);
		await run(npm.command, npm.args, { cwd: bootstrap, env, log: join(work, "npm-install.log") });
		npmCli = join(bootstrap, "node_modules/electrobun/bin/electrobun.cjs");
		resolver = createRequire(import.meta.url)(join(bootstrap, "node_modules/electrobun/bin/resolve-hutch.cjs"));
		assert.equal(resolver.ELECTROBUN_VERSION, version);
		assert.equal(resolver.PAIRED_HUTCH_VERSION, pins.hutch);
	}
	const { invokeHutch: invoke, initPublicTemplate } = createAcceptanceCommands({ hutch, npmCli, resolver, env, scratch, work });
	const channelArgs = releaseChannel(version) === "beta" ? ["--beta"] : [];
	await initPublicTemplate(["init", "public-app", "--template=hello-world", ...channelArgs]);
	if (hutchSource === "npm") assert.equal((await invoke("hutch-version", ["--version"])).trim(), pins.hutch);
	const publicProject = join(scratch, "public-app"); verifyProject(publicProject, version, pins);
	assert.ok(existsSync(join(publicProject, "node_modules/@types/bun/package.json")), "public template install task did not install dependencies");
	await invoke("public-build", ["electrobun", "build"], publicProject);
	await invoke("public-launch", ["electrobun", "run"], publicProject, {}, { timeout: 90_000, startupMarker: "Hello Electrobun app started!" });
	await invoke("spark-init", ["electrobun", "init", "spark-app", "--template=spark-bunny", ...channelArgs]);
	const sparkProject = join(scratch, "spark-app");
	verifyProject(sparkProject, version, pins);
	await checkSparkRebuild(sparkProject, invoke);
	const fixture = await fixtureCatalog(scratch, version, pins, catalog.revision);
	const token = randomUUID();
	const reportPath = join(work, "app-report.json");
	const fixtureEnv = { ELECTROBUN_ACCEPTANCE_TOKEN: token, ELECTROBUN_ACCEPTANCE_REPORT: reportPath, ELECTROBUN_ACCEPTANCE_API: "CryptoHasher" };
	try {
		await invoke("fixture-init", ["electrobun", "init", "fixture-app", "--template=template-acceptance", ...channelArgs], scratch,
			{ ...fixtureEnv, ELECTROBUN_TEMPLATES_BASE_URL: fixture.base });
	} finally { await fixture.close(); }
	const project = join(scratch, "fixture-app"); verifyProject(project, version, pins);
	assert.equal(JSON.parse(readFileSync(join(project, "install-result.json"), "utf8")).token, token);
	await invoke("fixture-build", ["electrobun", "build"], project, fixtureEnv);
	await invoke("fixture-launch", ["electrobun", "run"], project, fixtureEnv, { timeout: 90_000 });
	const report = JSON.parse(readFileSync(reportPath, "utf8")); validateReport(report, token);
	const result = { version, platform, hutchSource, tools: pins, publicTemplate: "hello-world", runtime: report.runtime, runtimeVersion: report.runtimeVersion, checks: report.checks };
	writeFileSync(join(work, "result.json"), JSON.stringify(result, null, 2));
	console.log(JSON.stringify(result, null, 2));
	return result;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
	const args = process.argv.slice(2);
	const options = {};
	for (let i = 0; i < args.length; i += 2) {
		assert.ok(["--version", "--platform", "--output", "--hutch-source"].includes(args[i]) && args[i + 1], "usage: --version X.Y.Z --platform PLATFORM --output DIRECTORY [--hutch-source npm|production-installer]");
		options[args[i].slice(2)] = args[i + 1];
	}
	await acceptPublishedTemplate(options);
}
