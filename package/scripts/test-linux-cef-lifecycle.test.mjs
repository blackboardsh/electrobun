import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { kitchenLauncher, lifecycleEnvironment, runLifecycle, verifyLifecycle } from "./test-linux-cef-lifecycle.mjs";

const event = (id, name, detail = "") =>
  `[CEF navigation] time=12ms view=${id} event=${name} code=0 detail=${detail}`;
const created = id => event(id, "browser-created");
const closed = id => event(id, "browser-close");
const navigate = (id, path) => event(id, "execute-url", `http://127.0.0.1:4123/${path}`);
const success = [
  created(3), navigate(3, "sibling"), created(18), navigate(18, "osr-live"), closed(18),
  created(19), closed(19), navigate(3, "after-osr-parent-close"),
  "PASS: Linux CEF pending/ready child removal, closing parents, and OSR teardown preserve live siblings",
  closed(3), "Auto-run test complete. Exiting with code 0...", "[stopEventLoop] All CEF browsers closed",
].join("\n");

test("checks the sibling and each browser ID through shutdown without requiring a final load-end", () => {
  assert.equal(verifyLifecycle(success), 3);
  assert.throws(() => verifyLifecycle(success.replace(closed(19), "")), /Unclosed CEF views: 19/);
  assert.throws(() => verifyLifecycle(success.replace(closed(19), closed(18))), /Unmatched CEF close/);
  assert.throws(() => verifyLifecycle(success.replace(created(19), created(18))), /Duplicate CEF creation/);
  assert.throws(() => verifyLifecycle(success.replace(created(19), "").replace(closed(19), "")), /pending OSR/);
  assert.throws(() => verifyLifecycle(success.replace(navigate(3, "after-osr-parent-close"), "")), /Sibling/);
  assert.throws(() => verifyLifecycle(success.replace(navigate(3, "after-osr-parent-close"),
    navigate(18, "after-osr-parent-close"))), /outside the lifetime/);
  assert.throws(() => verifyLifecycle(success.replace("PASS:", "skipped")), /sibling assertion/);
  assert.throws(() => verifyLifecycle(success.replace("code 0...", "code 1...")), /did not pass/);
  assert.throws(() => verifyLifecycle(success.replace("All CEF browsers closed", "")), /shutdown barrier/);
  assert.throws(() => verifyLifecycle(success.replaceAll(/^\[CEF navigation\].*$/gm, "")), /No CEF lifecycle trace/);
});

test("selects only the real Linux case, clearing inherited selectors", () => {
  const env = lifecycleEnvironment({ AUTO_RUN: "1", AUTO_RUN_CATEGORY: "GPU", AUTO_RUN_WGPU: "1",
    AUTO_RUN_TEST_NAME: "other", ELECTROBUN_KITCHEN_COVERAGE: "architecture",
    ELECTROBUN_TRACE_CEF_NAVIGATION: "0", DISPLAY: ":1" });
  assert.deepEqual(env, { AUTO_RUN_TEST_NAME: "Linux CEF child removal preserves its owner and siblings",
    ELECTROBUN_KITCHEN_COVERAGE: "full", ELECTROBUN_TRACE_CEF_NAVIGATION: "1", DISPLAY: ":1" });
});

function scratch(t) {
  const root = mkdtempSync(join(tmpdir(), "linux-cef-lifecycle-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}

test("rejects stale Kitchen variants and wrong-architecture artifacts", t => {
  const kitchen = scratch(t);
  const app = join(kitchen, "build/matrix/bun-cef/dev-linux-arm64/ElectrobunKitchenSink(bun-cef)-dev");
  mkdirSync(join(app, "bin"), { recursive: true });
  mkdirSync(join(app, "Resources"));
  const build = { mainProcess: "bun", defaultRenderer: "cef", availableRenderers: ["native", "cef"] };
  const version = { identifier: "sh.blackboard.electrobun-kitchen.bun-cef", channel: "dev" };
  const metadata = (name, data) => writeFileSync(join(app, "Resources", name), JSON.stringify(data));
  metadata("version.json", version);
  metadata("build.json", build);
  for (const name of ["launcher", "bun"]) writeFileSync(join(app, "bin", name), "", { mode: 0o755 });
  assert.throws(() => kitchenLauncher(kitchen, "arm64"), /libcef.so/);
  writeFileSync(join(app, "bin/libcef.so"), "");
  assert.equal(kitchenLauncher(kitchen, "arm64"), join(app, "bin/launcher"));
  assert.throws(() => kitchenLauncher(kitchen, "x64"), /dev-linux-x64/);
  for (const invalid of [{ mainProcess: "zig" }, { defaultRenderer: "native" }, { availableRenderers: ["native"] }]) {
    metadata("build.json", { ...build, ...invalid });
    assert.throws(() => kitchenLauncher(kitchen, "arm64"));
  }
  metadata("build.json", build);
  metadata("version.json", { ...version, identifier: "another-app" });
  assert.throws(() => kitchenLauncher(kitchen, "arm64"));
});

test("a success marker cannot hide a failed or hung launcher", { skip: process.platform === "win32" }, async t => {
  const launcher = join(scratch(t), "launcher");
  const install = tail => writeFileSync(launcher, `#!/bin/sh\ncat <<'EOF'\n${success}\nEOF\n${tail}\n`, { mode: 0o755 });
  install('printf "%s" "$HOME" > profile-used; exit 0');
  assert.equal(await runLifecycle(launcher, 5000), 3);
  const profile = readFileSync(join(launcher, "..", "profile-used"), "utf8");
  assert.notEqual(profile, process.env.HOME);
  assert.match(profile, /electrobun-cold-cef-/);
  assert.ok(!existsSync(profile));
  install('echo "*** stack smashing detected ***: terminated" >&2; exit 0');
  await assert.rejects(runLifecycle(launcher, 5000), /CEF helper aborted/);
  install("exit 11");
  await assert.rejects(runLifecycle(launcher, 5000), /launcher failed \(11\)/);
  install("exec sleep 30");
  await assert.rejects(runLifecycle(launcher, 100), /timed out/);
});
