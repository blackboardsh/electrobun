import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { blockerPowerShell, markWindowsRecoveryRequests, startWindowsUpdateBlocker } from "./updater-lifecycle-windows-blocker.mjs";

test("Windows blocker prefers an installed native PowerShell and retains the inbox fallback", () => {
  const root = String.raw`D:\Program Files`;
  const native = String.raw`D:\Program Files\PowerShell\7\pwsh.exe`;
  const installed = path => path === native;
  assert.equal(blockerPowerShell({ ProgramW6432: root, ProgramFiles: "C:\\Other" }, installed), native);
  assert.equal(blockerPowerShell({ ProgramFiles: root }, installed), native);
  assert.equal(blockerPowerShell({ ProgramFiles: root }, () => false), "powershell.exe");
  assert.equal(blockerPowerShell({}, () => true), "powershell.exe");
  assert.equal(blockerPowerShell({ ProgramFiles: "relative" }, () => true), "powershell.exe");
});

test("recovery uses the server's handoff boundary across clock skew and repeated metadata URLs", () => {
  const pathname = "/stable-win-x64-update.json";
  const requests = [{ time: 1003, pathname, status: 200 }];
  const start = markWindowsRecoveryRequests(requests, pathname);
  assert.throws(start, /real release host/);
  requests.push({ time: 1000, pathname, status: 200 },
    { time: 1007, pathname: "/stable-win-x64-checksum.json", status: 404 });
  assert.equal(start(), 1);
  assert.deepEqual(requests.slice(start()).map(r => r.status), [200, 404]);
});

test("missing or unsuccessful recovery metadata cannot be masked by another request", () => {
  for (const first of [{ pathname: "/checksum.json", status: 200 }, { pathname: "/update.json", status: 404 }]) {
    const requests = [];
    const start = markWindowsRecoveryRequests(requests, "/update.json");
    requests.push(first, { pathname: "/update.json", status: 200 });
    assert.throws(start, /recovery/);
  }
});

for (const kind of ["directory", "file"]) {
  test(`a real Windows ${kind} handle blocks the enclosing app rename until release`, {
    skip: process.platform !== "win32", timeout: 45_000,
  }, async t => {
    const root = await mkdtemp(join(tmpdir(), "electrobun-update-blocker-"));
    t.after(() => rm(root, { recursive: true, force: true }));
    const app = join(root, "app");
    const bin = join(app, "bin");
    await mkdir(bin, { recursive: true });
    const payload = join(bin, "held.txt");
    await writeFile(payload, "preserved fixture\n");
    const blocker = await startWindowsUpdateBlocker({
      path: kind === "directory" ? bin : payload,
      signalDirectory: join(root, "signals"), label: `held-${kind}`, timeoutMs: 30_000,
    });
    try {
      assert.equal(blocker.ready.kind, kind);
      assert.equal(blocker.ready.shareDelete, false);
      await assert.rejects(rename(app, join(root, "app.previous")), error =>
        error.code === "EPERM" || error.code === "EACCES" || error.code === "EBUSY");
      assert.equal(await readFile(payload, "utf8"), "preserved fixture\n", "shared reads remain available");
      await writeFile(payload, "updated fixture\n");
    } finally { await blocker.release(); }
    assert.equal((await blocker.release()).code, 0, "release must be idempotent");
    await rename(app, join(root, "app.previous"));
    assert.equal(await readFile(join(root, "app.previous", "bin", "held.txt"), "utf8"), "updated fixture\n");
  });
}

test("a locked standalone Windows manager permits both bundle moves but rejects manager replacement", {
  skip: process.platform !== "win32", timeout: 45_000,
}, async t => {
  const root = await mkdtemp(join(tmpdir(), "electrobun-rollback-blocker-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const app = join(root, "app");
  const stage = join(root, "stage");
  const previous = join(root, "app.previous");
  const manager = join(root, "uninstall.exe");
  const replacement = join(root, "replacement.exe");
  await mkdir(app);
  await mkdir(stage);
  await writeFile(manager, "old");
  await writeFile(replacement, "new");
  const blocker = await startWindowsUpdateBlocker({
    path: manager, signalDirectory: join(root, "signals"), timeoutMs: 30_000,
  });
  try {
    await rename(app, previous);
    await rename(stage, app);
    await assert.rejects(rename(replacement, manager), error =>
      error.code === "EPERM" || error.code === "EACCES" || error.code === "EBUSY");
    assert.equal(await readFile(manager, "utf8"), "old");
    await rename(app, stage);
    await rename(previous, app);
  } finally { await blocker.release(); }
  await rename(replacement, manager);
  assert.equal(await readFile(manager, "utf8"), "new");
});

test("a missing Windows blocker target reports startup failure instead of readiness", {
  skip: process.platform !== "win32", timeout: 45_000,
}, async t => {
  const root = await mkdtemp(join(tmpdir(), "electrobun-update-blocker-missing-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  await assert.rejects(startWindowsUpdateBlocker({
    path: join(root, "missing"), signalDirectory: join(root, "signals"), timeoutMs: 30_000,
  }), /exited/);
});
