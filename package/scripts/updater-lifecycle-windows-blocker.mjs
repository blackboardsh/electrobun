import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, realpathSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("./updater-lifecycle-windows-blocker.ps1", import.meta.url));
const outputLimit = 64 * 1024;
const stopGraceMs = 5_000;

// Called when the source app publishes its apply plan. Its downloads have
// finished and the helper has yet to relaunch it. Keep the server's order
// even if the app and server sample slightly different wall clocks.
export function markWindowsRecoveryRequests(requests, metadataPath) {
  const start = requests.length;
  return () => {
    const first = requests[start];
    assert.ok(first, "recovery must use the real release host");
    assert.equal(first.pathname, metadataPath, "recovery must start with fresh update metadata");
    assert.equal(first.status, 200, "recovery metadata must have been served successfully");
    return start;
  };
}
const sleep = milliseconds => new Promise(resolvePromise => setTimeout(resolvePromise, milliseconds));

// The hosted ARM64 image can spend the entire acquisition deadline
// starting Windows PowerShell and compiling Add-Type. Prefer the installed
// native PowerShell 7 host, but keep the inbox host for other installations.
export function blockerPowerShell(environment, installed = existsSync) {
  const root = environment.ProgramW6432 || environment.ProgramFiles;
  if (root && win32.isAbsolute(root)) {
    const pwsh = win32.join(root, "PowerShell", "7", "pwsh.exe");
    if (installed(pwsh)) return pwsh;
  }
  return "powershell.exe";
}

/** Resolve only after a separate process holds a real Windows sharing handle. */
export async function startWindowsUpdateBlocker({
  path,
  signalDirectory,
  label = "update-blocker",
  environment = process.env,
  timeoutMs = 120_000,
}) {
  assert.equal(process.platform, "win32", "Windows update blockers require Windows");
  assert.ok(Number.isSafeInteger(timeoutMs) && timeoutMs >= 1_000 && timeoutMs <= 2_147_000_000,
    "blocker timeout must be an integer number of milliseconds between 1000 and 2147000000");
  const target = resolve(path);
  const signals = resolve(signalDirectory);
  await mkdir(signals, { recursive: true });
  const token = `${label.replace(/[^a-zA-Z0-9_-]/g, "-")}-${randomBytes(6).toString("hex")}`;
  const readyPath = join(signals, `${token}.ready.json`);
  const releasePath = join(signals, `${token}.release`);
  const child = spawn(blockerPowerShell(environment), [
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script,
    "-TargetPath", target, "-ReadyPath", readyPath, "-ReleasePath", releasePath,
    "-LifetimeMilliseconds", String(timeoutMs),
  ], {
    // A current working directory inside the app would itself obstruct rename.
    cwd: dirname(script), env: environment, windowsHide: true, stdio: ["ignore", "pipe", "pipe"],
  });
  let stdout = Buffer.alloc(0);
  let stderr = Buffer.alloc(0);
  let finished = false;
  let timedOut = false;
  let hardTimer;
  const completion = new Promise((resolvePromise, reject) => {
    child.stdout.on("data", chunk => { stdout = Buffer.concat([stdout, chunk]).subarray(-outputLimit); });
    child.stderr.on("data", chunk => { stderr = Buffer.concat([stderr, chunk]).subarray(-outputLimit); });
    child.once("error", error => {
      finished = true;
      clearTimeout(hardTimer);
      reject(new Error(`${label} could not start: ${error.message}`, { cause: error }));
    });
    child.once("close", (code, signal) => {
      finished = true;
      clearTimeout(hardTimer);
      const result = { pid: child.pid, code, signal, timedOut, stdout: stdout.toString(), stderr: stderr.toString() };
      if (code === 0 && !timedOut) resolvePromise(result);
      else reject(Object.assign(new Error(`${label} exited (${timedOut ? "timeout" : code ?? signal}):\n${result.stderr}\n${result.stdout}`), { result }));
    });
  });
  // Startup polls this promise; callers may then wait until their later release.
  // Keep an unexpected exit handled in between those two explicit observations.
  completion.catch(() => {});
  hardTimer = setTimeout(() => {
    timedOut = true;
    child.kill();
  }, timeoutMs + stopGraceMs);
  hardTimer.unref();

  let releasePromise;
  const release = () => releasePromise ??= (async () => {
    let timer;
    try {
      if (!finished) await writeFile(releasePath, "release\n", "utf8");
      return await Promise.race([
        completion,
        new Promise((_resolve, reject) => {
          timer = setTimeout(() => {
            child.kill();
            reject(new Error(`${label} did not release its handle within ${stopGraceMs}ms`));
          }, stopGraceMs);
        }),
      ]);
    } catch (error) {
      if (!finished) {
        child.kill();
        // Let Windows close the process handles before fixture cleanup tries
        // to remove the held directory, even if the release marker failed.
        await Promise.race([completion.catch(() => {}), sleep(1_000)]);
      }
      throw error;
    } finally { clearTimeout(timer); }
  })();

  try {
    const deadline = Date.now() + Math.min(timeoutMs, 30_000);
    for (;;) {
      if (finished) {
        await completion;
        throw new Error(`${label} exited before reporting its held handle`);
      }
      try {
        const ready = JSON.parse(await readFile(readyPath, "utf8"));
        assert.equal(ready.pid, child.pid, "blocker readiness came from a different process");
        assert.equal(realpathSync.native(ready.path).toLowerCase(), realpathSync.native(target).toLowerCase(),
          "blocker opened a different path");
        assert.ok(ready.kind === "file" || ready.kind === "directory", "blocker did not report a filesystem handle");
        assert.equal(ready.shareMode, 3, "blocker must allow shared reads and writes only");
        assert.equal(ready.shareDelete, false, "blocker must withhold delete sharing");
        return { pid: child.pid, ready, readyPath, releasePath, release, completion };
      } catch (error) {
        if (error.code !== "ENOENT") throw error;
      }
      if (Date.now() >= deadline) throw new Error(`${label} did not acquire its handle before the startup deadline`);
      await sleep(50);
    }
  } catch (error) {
    await release().catch(() => {});
    throw error;
  }
}
