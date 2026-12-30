// ELECTROBUN_TEST_BUN and ELECTROBUN_TEST_LAUNCHER must point to real binaries.
// Stub only the Core event loop so a display server isn't required.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

const bun = process.env.ELECTROBUN_TEST_BUN;
const launcher = process.env.ELECTROBUN_TEST_LAUNCHER;
const mac = process.platform === "darwin";
const core = `
#include <stdbool.h>
bool electrobun_core_prepare_js_host(void) { return true; }
int electrobun_core_run_main_thread(const char *id, const char *name, const char *channel, int flags) { return 0; }
const char *electrobun_core_last_error(void) { return ""; }
`;

test("Bun script launcher preserves the worker argv boundary", {
  skip: !bun || process.platform === "win32",
}, async t => {
  assert.ok(launcher, "Set ELECTROBUN_TEST_LAUNCHER");
  const dir = await mkdtemp(join(tmpdir(), "worker é "));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  const resources = join(dir, "Resources");
  const app = join(resources, "app", "bun");
  await mkdir(bin);
  await mkdir(app, { recursive: true });
  await copyFile(launcher, join(bin, "launcher"));
  await copyFile(bun, join(bin, "bun"));
  const version = execFileSync(bun, ["--version"], { encoding: "utf8" }).trim();
  execFileSync("cc", [mac ? "-dynamiclib" : "-shared", "-fPIC", "-x", "c", "-",
    "-o", join(bin, "libElectrobunCore." + (mac ? "dylib" : "so"))], { input: core });
  execFileSync(resolve(bun), ["build", "main.ts", "--target=bun", "--outfile", join(resources, "main.js")],
    { cwd: import.meta.dirname });
  await writeFile(join(app, "index.js"), `
    import { writeFileSync } from "node:fs";
    writeFileSync(process.env.REPORT, JSON.stringify({
      worker: !Bun.isMainThread, version: Bun.version,
      argv: process.argv.slice(2), bunArgv: Bun.argv.slice(2), flags: process.execArgv,
    }));
  `);
  for (const channel of ["dev", "canary"]) {
    await writeFile(join(resources, "version.json"), JSON.stringify({ channel }));
    for (const flags of [[], ["--smol", "--no-env-file"]]) {
      await writeFile(join(resources, "build.json"), JSON.stringify({
        mainProcess: "bun", runtime: { bunFlags: flags },
      }));
      for (const argv of [[], ["--version", "", "two words", "雪", 'a"b', "probe://open", "--", "--automation"]]) {
        await t.test(`${channel} ${flags.length} flags, ${argv.length} args`, async () => {
          const REPORT = join(dir, `${channel}-${flags.length}-${argv.length}.json`);
          execFileSync(join(bin, "launcher"), argv, {
            cwd: dir, env: { ...process.env, REPORT }, timeout: 15_000,
          });
          assert.deepEqual(JSON.parse(await readFile(REPORT, "utf8")), {
            worker: true, version, argv, bunArgv: argv, flags,
          });
        });
      }
    }
  }
});
