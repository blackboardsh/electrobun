import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import test from "node:test";
import { systemTarBinary } from "./windows-tar.mjs";

const archiveFormats = [
  { ext: "tar.gz", compression: "z" },
  { ext: "tar.xz", compression: "J" },
  { ext: "tar.bz2", compression: "j" },
];

function withOverride(value, callback) {
  const previous = process.env.ELECTROBUN_WINDOWS_TAR_BINARY;
  if (value === undefined) delete process.env.ELECTROBUN_WINDOWS_TAR_BINARY;
  else process.env.ELECTROBUN_WINDOWS_TAR_BINARY = value;
  try { return callback(); }
  finally {
    if (previous === undefined) delete process.env.ELECTROBUN_WINDOWS_TAR_BINARY;
    else process.env.ELECTROBUN_WINDOWS_TAR_BINARY = previous;
  }
}

function gitTarFirstEnvironment() {
  const env = { ...process.env };
  const gitTarDirectory = "C:\\Program Files\\Git\\usr\\bin";
  if (existsSync(join(gitTarDirectory, "tar.exe"))) env.PATH = gitTarDirectory + delimiter + env.PATH;
  return env;
}

function runTar(binary, args, cwd, env) {
  const result = spawnSync(binary, args, { cwd, env, encoding: "utf8", windowsHide: true, timeout: 30_000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
}

test("non-Windows tar ignores the Windows-only override", { skip: process.platform === "win32" }, () => {
  withOverride("not an executable", () => assert.equal(systemTarBinary(), "tar"));
});

test("Windows tar defaults to the native System32 executable", { skip: process.platform !== "win32" }, () => {
  withOverride(undefined, () => assert.equal(systemTarBinary(), join(process.env.SystemRoot ?? process.env.SYSTEMROOT ?? "C:\\Windows", "System32", "tar.exe")));
});

test("Windows tar override requires an absolute existing executable file", { skip: process.platform !== "win32" }, async () => {
  const root = await mkdtemp(join(tmpdir(), "electrobun tar override é "));
  try {
    const candidate = join(root, "native tar.EXE");
    await writeFile(candidate, "MZ selection fixture");
    withOverride(candidate, () => assert.equal(systemTarBinary(), candidate));
    for (const invalid of ["", " ", "tar.exe", "C:tar.exe", "\\tar.exe", join(root, "tar.cmd")]) {
      withOverride(invalid, () => assert.throws(systemTarBinary, /absolute Windows path to an \.exe file/));
    }
    withOverride(join(root, "missing.exe"), () => assert.throws(systemTarBinary, /existing \.exe file/));
    const directory = join(root, "directory.exe");
    await mkdir(directory);
    withOverride(directory, () => assert.throws(systemTarBinary, /existing \.exe file/));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("Windows vendoring extracts native absolute and relative paths with Git Bash tar on PATH", {
  skip: process.platform !== "win32",
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "electrobun tar é "));
  const env = gitTarFirstEnvironment();
  const tar = systemTarBinary();
  assert.equal(tar, env.ELECTROBUN_WINDOWS_TAR_BINARY ?? join(process.env.SystemRoot ?? process.env.SYSTEMROOT ?? "C:\\Windows", "System32", "tar.exe"));
  const run = (args) => runTar(tar, args, root, env);
  try {
    await mkdir(join(root, "source"));
    await writeFile(join(root, "source", "payload.txt"), "vendored payload\n");
    for (const format of archiveFormats) {
      const archive = join(root, `archive with spaces.${format.ext}`);
      run([`-c${format.compression}f`, archive, "-C", join(root, "source"), "payload.txt"]);
      for (const absolute of [false, true]) {
        const output = `${format.ext}-${absolute ? "absolute" : "relative"}`;
        await mkdir(join(root, output));
        run([`-x${format.compression}f`, archive, "-C", absolute ? join(root, output) : output]);
        assert.equal(await readFile(join(root, output, "payload.txt"), "utf8"), "vendored payload\n");
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
