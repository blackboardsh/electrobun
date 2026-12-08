import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { realpathSync } from "node:fs";
import { readFile, rename, writeFile } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import { promisify } from "node:util";

const execute = promisify(execFile);
const normalize = path => realpathSync.native(path).replaceAll("\\", "/").toLowerCase();

export async function windowsProcessesAtImages(imagePaths, environment) {
  const expected = imagePaths.map(path => {
    try { return normalize(path); }
    catch (error) {
      if (error.code !== "ENOENT") throw error;
      // A helper can remove its executable before the exit poll. Preserve its
      // exact filename under the physical TEMP directory instead of requiring
      // the already-cleaned leaf to still exist.
      return join(realpathSync.native(dirname(path)), basename(path)).replaceAll("\\", "/").toLowerCase();
    }
  });
  const { stdout } = await execute("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command",
    "$ErrorActionPreference = 'Stop'; [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); " +
    // CIM commonly reports a long path while TEMP contains its 8.3 alias.
    // Filter only after resolving both physical paths, never by a prefix or
    // basename that could accidentally include another installed application.
    "@(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath } | " +
    "ForEach-Object { [pscustomobject]@{ pid = [int]$_.ProcessId; parentPid = [int]$_.ParentProcessId; imagePath = $_.ExecutablePath; createdAt = $_.CreationDate.ToUniversalTime().ToString('o') } }) | ConvertTo-Json -Compress"], {
    env: environment,
    windowsHide: true, timeout: 15_000, maxBuffer: 1024 * 1024, encoding: "utf8",
  });
  const parsed = stdout.trim() ? JSON.parse(stdout) : [];
  const entries = [];
  for (const entry of Array.isArray(parsed) ? parsed : [parsed]) {
    let physical;
    try { physical = realpathSync.native(entry.imagePath); }
    catch (error) {
      // Unrelated protected processes and processes exiting during the CIM
      // snapshot need not expose a readable image to this disposable user.
      if (["ENOENT", "EACCES", "EPERM"].includes(error.code)) continue;
      throw error;
    }
    if (!expected.includes(physical.replaceAll("\\", "/").toLowerCase())) continue;
    entry.imagePath = physical;
    assert.ok(Number.isSafeInteger(entry.pid) && entry.pid > 0, "CIM returned an invalid instance PID");
    assert.equal(typeof entry.createdAt, "string", "CIM must report a process creation time");
    entries.push(entry);
  }
  return entries;
}

export async function startWindowsExtraInstance({
  runToken, signalDirectory, appBundlePath, sourceHash, environment = process.env, spawnInstalled, waitFor,
}) {
  assert.equal(process.platform, "win32", "Extra installed-instance coverage requires Windows");
  const launcher = spawnInstalled({ env: { ...environment, ELECTROBUN_UPDATER_E2E_HOLD_INSTANCE: runToken } });
  assert.ok(Number.isSafeInteger(launcher.pid) && launcher.pid > 0, "The extra launcher did not start");
  const launcherPath = join(appBundlePath, "bin", "launcher.exe");
  const readyPath = join(signalDirectory, `held-instance-${launcher.pid}.ready.json`);
  const releasePath = join(signalDirectory, `held-instance-${launcher.pid}.release.json`);
  let ready;
  let releasePromise;
  const release = () => releasePromise ??= (async () => {
    const partial = `${releasePath}.partial`;
    // A readiness timeout must still release a runtime that starts late. The
    // private run token and exact launcher PID bind this startup cancellation.
    await writeFile(partial, `${JSON.stringify({ runToken, launcherPid: launcher.pid,
      ...(ready ? { pid: ready.pid } : { cancelStartup: true }) })}\n`);
    await rename(partial, releasePath);
    await waitFor("held installed instance clean exit", () => launcher.exitCode !== null || launcher.signalCode !== null, 15_000);
    assert.equal(launcher.exitCode, 0, "The held installed launcher must exit cleanly");
  })();
  try {
    ready = await waitFor("real second installed launcher and runtime", async () => {
      assert.equal(launcher.exitCode, null, "The extra launcher exited before readiness");
      assert.equal(launcher.signalCode, null, "The extra launcher was terminated before readiness");
      try { return JSON.parse(await readFile(readyPath, "utf8")); }
      catch (error) { if (error.code === "ENOENT") return false; throw error; }
    }, 30_000);
    assert.equal(ready.runToken, runToken);
    assert.equal(ready.launcherPid, launcher.pid);
    assert.ok(Number.isSafeInteger(ready.pid) && ready.pid > 0 && ready.pid !== launcher.pid);
    assert.equal(ready.hash, sourceHash);
    assert.equal(normalize(ready.appBundlePath), normalize(appBundlePath));
    assert.equal(normalize(dirname(ready.executablePath)), normalize(join(appBundlePath, "bin")));
    const images = [launcherPath, ready.executablePath];
    const processes = await windowsProcessesAtImages(images, environment);
    const launcherIdentity = processes.find(entry => entry.pid === launcher.pid && normalize(entry.imagePath) === normalize(launcherPath));
    const runtimeIdentity = processes.find(entry => entry.pid === ready.pid && normalize(entry.imagePath) === normalize(ready.executablePath));
    assert.ok(launcherIdentity, "The extra launcher must execute from the real installation");
    assert.ok(runtimeIdentity, "The held runtime must execute from the real installation");
    assert.equal(runtimeIdentity.parentPid, launcher.pid, "The held runtime must belong to its real launcher");
    return { launcher, pid: ready.pid, launcherPid: launcher.pid, ready, release,
      images, identities: [launcherIdentity, runtimeIdentity] };
  } catch (error) {
    await release().catch(() => {});
    throw error;
  }
}

/** Call after the original apply parent exits and its durable failure is recorded. */
export async function assertOnlyHeldWindowsInstance({
  instance, helperPid, helperPath, signalDirectory, environment = process.env, waitFor, result,
  recordedEvents, eventStart,
}) {
  assert.equal(process.platform, "win32");
  assert.equal(result.success, false, "The extra-instance check requires an actual failed apply");
  await waitFor("failed native helper exit before counting recovered instances", async () =>
    !(await windowsProcessesAtImages([helperPath], environment)).some(entry => entry.pid === helperPid), 30_000);
  const processes = await windowsProcessesAtImages(instance.images, environment);
  assert.ok(Number.isSafeInteger(eventStart) && eventStart >= 0, "Capture the event offset after the original parent exits");
  const extraLaunches = recordedEvents().slice(eventStart).filter(event => event.event === "launched" && event.pid !== instance.pid);
  const proofPath = join(signalDirectory, "windows-extra-instance-recovery.json");
  await writeFile(proofPath, `${JSON.stringify({ result, held: instance.ready,
    expectedProcesses: instance.identities, observedProcesses: processes, extraLaunches,
    observedAt: new Date().toISOString() }, null, 2)}\n`);
  for (const identity of instance.identities) {
    const actual = processes.find(entry => entry.pid === identity.pid && entry.createdAt === identity.createdAt &&
      normalize(entry.imagePath) === normalize(identity.imagePath));
    assert.ok(actual, `The existing instance must survive update failure (${identity.pid}); evidence: ${proofPath}`);
  }
  const unexpected = processes.filter(entry => !instance.identities.some(identity =>
    entry.pid === identity.pid && entry.createdAt === identity.createdAt && normalize(entry.imagePath) === normalize(identity.imagePath)));
  assert.deepEqual(unexpected, [], `Failed apply must not launch an extra copy while the existing instance remains open; evidence: ${proofPath}`);
  assert.deepEqual(extraLaunches, [], `Failed apply must not start a short-lived extra recovery instance; evidence: ${proofPath}`);
  return { proofPath, processes };
}
