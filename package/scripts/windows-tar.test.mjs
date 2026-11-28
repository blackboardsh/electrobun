import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import test from "node:test";
import { systemTarBinary } from "./windows-tar.mjs";

test("Windows vendoring extracts native absolute and relative paths with Git Bash tar on PATH", {
  skip: process.platform !== "win32",
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "electrobun tar é "));
  const gitTarDirectory = "C:\\Program Files\\Git\\usr\\bin";
  const env = { ...process.env };
  if (existsSync(join(gitTarDirectory, "tar.exe"))) env.PATH = gitTarDirectory + delimiter + env.PATH;
  const tar = systemTarBinary();
  assert.match(tar, /[\\/]System32[\\/]tar\.exe$/i);
  const run = (args) => {
    const result = spawnSync(tar, args, { cwd: root, env, encoding: "utf8", windowsHide: true });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
  };
  try {
    await mkdir(join(root, "source"));
    await writeFile(join(root, "source", "payload.txt"), "vendored payload\n");
    for (const format of [{ ext: "tar.gz", compression: "z" }, { ext: "tar.xz", compression: "J" }]) {
      const archive = join(root, `archive with spaces.${format.ext}`);
      run([`-c${format.compression}f`, archive, "-C", join(root, "source"), "payload.txt"]);
      for (const absolute of [false, true]) {
        const output = `${format.compression}-${absolute ? "absolute" : "relative"}`;
        await mkdir(join(root, output));
        run([`-x${format.compression}f`, archive, "-C", absolute ? join(root, output) : output]);
        assert.equal(await readFile(join(root, output, "payload.txt"), "utf8"), "vendored payload\n");
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
