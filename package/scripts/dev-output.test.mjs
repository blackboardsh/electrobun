import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import test from "node:test";
import { runCommand, runCommandWithSignalForwarding } from "./dev.ts";

function command(program) {
	return {
		label: "Output capture fixture",
		command: process.execPath,
		args: ["-e", program],
		cwd: process.cwd(),
	};
}

test("records both child streams while preserving bytes through process close", async () => {
	const chunks = { stdout: [], stderr: [] };
	await runCommandWithSignalForwarding(command(
		"process.stdout.write('stdout ✓\\n'); process.stderr.write('stderr ✓\\n');",
	), {
		onOutput(stream, chunk) {
			assert.ok(Buffer.isBuffer(chunk));
			chunks[stream].push(chunk);
		},
	});
	assert.equal(Buffer.concat(chunks.stdout).toString(), "stdout ✓\n");
	assert.equal(Buffer.concat(chunks.stderr).toString(), "stderr ✓\n");
});

test("retains the failed assertion and exit status from a failing child", async () => {
	let output = "";
	await assert.rejects(runCommandWithSignalForwarding(command(
		"process.stderr.write('specific assertion failed\\n'); process.exitCode = 7;",
	), {
		onOutput(_stream, chunk) { output += chunk.toString(); },
	}), (error) => {
		assert.equal(error.status, 7);
		assert.equal(error.signal, null);
		return true;
	});
	assert.equal(output, "specific assertion failed\n");
});

test("a failed output recorder terminates its child and reports the original cause", { timeout: 10_000 }, async () => {
	const recordingFailure = new Error("fixture disk full");
	let childPid;
	const signalListenerCounts = [process.listenerCount("SIGINT"), process.listenerCount("SIGTERM")];
	await assert.rejects(runCommandWithSignalForwarding(command(
		"process.stdout.write(String(process.pid) + '\\n'); setInterval(() => {}, 1000);",
	), {
		onOutput(_stream, chunk) {
			childPid = Number(chunk.toString().trim());
			throw recordingFailure;
		},
	}), (error) => {
		assert.match(error.message, /Could not record output/);
		assert.equal(error.cause, recordingFailure);
		return true;
	});
	assert.ok(Number.isInteger(childPid) && childPid > 0);
	assert.throws(() => process.kill(childPid, 0), { code: "ESRCH" });
	assert.deepEqual([process.listenerCount("SIGINT"), process.listenerCount("SIGTERM")], signalListenerCounts);
});

test("a missing child executable remains a normal start failure with capture enabled", async () => {
	await assert.rejects(runCommandWithSignalForwarding({
		...command(""), command: `${process.execPath}.missing-fixture`,
	}, { onOutput() {} }), (error) => {
		assert.match(error.message, /Failed to start/);
		assert.equal(error.code, "ENOENT");
		assert.equal(error.cause.code, "ENOENT");
		return true;
	});
});

test("overlapping Windows checks terminate their own child and grandchild if logging fails", {
	skip: process.platform !== "win32", timeout: 20_000,
}, async () => {
	let ready = "";
	await assert.rejects(runCommandWithSignalForwarding(command(`
		const { spawn } = require("node:child_process");
		const worker = spawn(process.execPath, ["-e", "setTimeout(() => {}, 30000)"],
			{ stdio: "ignore", windowsHide: true });
		worker.once("spawn", () => console.log(JSON.stringify([process.pid, worker.pid])));
	`), {
		stopWindowsTree: true,
		onOutput(stream, chunk) {
			if (stream === "stdout") ready += chunk.toString();
			if (ready.includes("\n")) throw new Error("fixture output failure");
		},
	}), /Could not record output/);
	const pids = JSON.parse(ready);
	assert.equal(pids.length, 2);
	for (const pid of pids) {
		assert.ok(Number.isSafeInteger(pid) && pid > 0);
		for (let attempt = 0; attempt < 40; attempt++) {
			try { process.kill(pid, 0); }
			catch (error) {
				assert.equal(error.code, "ESRCH");
				break;
			}
			await delay(50);
		}
		assert.throws(() => process.kill(pid, 0), { code: "ESRCH" });
	}
});

test("child and Kitchen grandchild omit inherited selectors while preserving explicit focused selections", { timeout: 20_000 }, async () => {
	const directory = mkdtempSync(join(tmpdir(), "electrobun-command-environment-"));
	const selectors = ["AUTO_RUN", "AUTO_RUN_TEST_NAME", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU"];
	const inherited = Object.fromEntries(selectors.map(key => [key, process.env[key]]));
	const probe = join(directory, "probe.mjs");
	const report = join(directory, "environment.json");
	const matrixModule = new URL("../../kitchen/scripts/kitchen-matrix-plan.ts", import.meta.url).href;
	writeFileSync(probe, `
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { kitchenVariantEnvironment } from ${JSON.stringify(matrixModule)};
const keys = ${JSON.stringify([...selectors, "ELECTROBUN_KITCHEN_COVERAGE", "ELECTROBUN_ENV_EMPTY_CONTROL"])};
const snapshot = () => Object.fromEntries(keys.map(key => [key, {
  present: Object.hasOwn(process.env, key), value: process.env[key] ?? null,
}]));
if (process.argv[2] === "grandchild") {
  writeFileSync(process.env.ELECTROBUN_ENV_REPORT, JSON.stringify(snapshot()));
} else {
  const expected = snapshot();
  const child = spawnSync(process.execPath, [import.meta.filename, "grandchild"], {
    env: kitchenVariantEnvironment(process.env, { mainProcess: "zig", renderer: "native" }), stdio: "inherit",
  });
  if (child.error) throw child.error;
  if (child.status !== 0) process.exit(child.status ?? 1);
  writeFileSync(process.env.ELECTROBUN_ENV_REPORT + ".child", JSON.stringify(expected));
}
`);
	try {
		for (const key of selectors) process.env[key] = "inherited-competing-selection";
		for (const execute of [runCommand, runCommandWithSignalForwarding]) {
			for (const selection of [{ AUTO_RUN: "1" }, { AUTO_RUN_TEST_NAME: "Exact native regression" }, { AUTO_RUN_CATEGORY: "Babylon" }]) {
				const overrides = { ...Object.fromEntries(selectors.map(key => [key, undefined])), ...selection,
					ELECTROBUN_KITCHEN_COVERAGE: "full", ELECTROBUN_ENV_EMPTY_CONTROL: "", ELECTROBUN_ENV_REPORT: report };
				await execute({ label: "Selector inheritance regression", command: process.execPath, args: [probe], cwd: directory, env: overrides });
				const expected = Object.fromEntries([...selectors, "ELECTROBUN_KITCHEN_COVERAGE", "ELECTROBUN_ENV_EMPTY_CONTROL"]
					.map(key => [key, { present: overrides[key] !== undefined, value: overrides[key] ?? null }]));
				assert.deepEqual(JSON.parse(readFileSync(report, "utf8")), expected, "the native app's environment must omit cleared selectors");
				assert.deepEqual(JSON.parse(readFileSync(report + ".child", "utf8")), expected, "the Kitchen supervisor must receive the same selector semantics");
			}
		}
	} finally {
		for (const [key, value] of Object.entries(inherited)) {
			if (value === undefined) delete process.env[key]; else process.env[key] = value;
		}
		rmSync(directory, { recursive: true, force: true });
	}
});
