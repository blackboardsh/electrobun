import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFile, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

// Run on a native host with ELECTROBUN_TEST_LAUNCHER pointing at the built
// launcher and its sibling Core library. No display or GUI session is needed.
const win = process.platform === "win32";
const ext = win ? ".exe" : "";
const lib = win ? "dll" : process.platform === "darwin" ? "dylib" : "so";
const core = win ? "ElectrobunCore.dll" : `libElectrobunCore.${lib}`;
const zig = process.env.ZIG_BINARY || join(import.meta.dirname, "..", "vendors", "zig", "zig" + ext);
const launcher = process.env.ELECTROBUN_TEST_LAUNCHER;

test("desktop relaunch yields to its own loop and preserves one exact replacement", {
  skip: !launcher, timeout: 270_000,
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "desktop relaunch "));
  try {
    const bin = join(root, "bin");
    const resources = join(root, "Resources");
    await mkdir(bin);
    await mkdir(resources);
    await copyFile(resolve(launcher), join(bin, "launcher" + ext));
    await copyFile(resolve(launcher, "..", core), join(bin, core));
    await writeFile(join(resources, "build.json"), JSON.stringify({ mainProcess: "zig" }));
    await writeFile(join(resources, "version.json"), JSON.stringify({ channel: "dev" }));
    const source = join(import.meta.dirname, "fixtures", "desktop-relaunch.zig");
    for (const [name, flags] of [
      ["main" + ext, ["build-exe"]],
      ["libNativeWrapper." + lib, ["build-lib", "-dynamic"]],
    ]) {
      const built = spawnSync(zig, [...flags, source, "-lc", "-femit-bin=" + join(bin, name)],
        { encoding: "utf8", timeout: 120_000 });
      assert.ifError(built.error);
      assert.equal(built.status, 0, built.stderr);
    }
    const child = spawnSync(join(bin, "launcher" + ext), [], { cwd: root, encoding: "utf8", timeout: 15_000 });
    assert.ifError(child.error);
    assert.equal(child.status, 77, `${child.stdout}\n${child.stderr}`);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
