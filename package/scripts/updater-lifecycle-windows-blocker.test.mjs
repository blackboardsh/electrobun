import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { startWindowsUpdateBlocker } from "./updater-lifecycle-windows-blocker.mjs";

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

test("a missing Windows blocker target reports startup failure instead of readiness", {
  skip: process.platform !== "win32", timeout: 45_000,
}, async t => {
  const root = await mkdtemp(join(tmpdir(), "electrobun-update-blocker-missing-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  await assert.rejects(startWindowsUpdateBlocker({
    path: join(root, "missing"), signalDirectory: join(root, "signals"), timeoutMs: 30_000,
  }), /exited/);
});
