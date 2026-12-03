import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import test from "node:test";
import { systemTarBinary } from "./windows-tar.mjs";

// Independently encoded with Python's tarfile/lzma/bz2 standard libraries.
// Both archives contain outer/payload.txt with "vendored payload\n"; the
// extractor under test is not used to generate these fixtures.
const compressedFixtures = [
  { ext: "tar.xz", compression: "J", base64: "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AHJdADedStVTQEJENvJCxCCkvW1JhK9tO2f0Lc/fAD3Qr2Msn6cua5keYExa9zXIJBtDvwFLeW5gGL2KF35BbbpsCJqlKTGGnE91YYM7gZSVg43bsImpmJpyIetvokHbe8lsQlRwKdf6LiMyLvIGGsePXyiyAAAAAD611JGbiLU9AAGOAYBQAABOEGpbscRn+wIAAAAABFla" },
  { ext: "tar.bz2", compression: "j", base64: "QlpoOTFBWSZTWUwobgkAAHh9gMqQIABAAfUAAADmBd9gCAggAHUNU9Ifqg009RoGQ2oElE0aGmmg0AB9zAahA9yEIlxhWShY9AhgTaMH3uE5giLqhGu9UfkCUEhpMc9JNfSwPg2lv28wozOo1vy4E0kH4u5IpwoSCYUNwSA=" },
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
    for (const format of [{ ext: "tar.gz", compression: "z" }, ...compressedFixtures]) {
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

test("Windows native tar extracts independent xz and bzip2 fixtures with CEF component stripping", {
  skip: process.platform !== "win32",
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "electrobun tar 用戶 é [fixture] "));
  const env = gitTarFirstEnvironment();
  const tar = systemTarBinary();
  try {
    for (const format of compressedFixtures) {
      const archive = join(root, `cold archive [fixture].${format.ext}`);
      await writeFile(archive, Buffer.from(format.base64, "base64"));
      for (const absolute of [false, true]) {
        const output = `${format.compression}-${absolute ? "absolute" : "relative"}`;
        await mkdir(join(root, output));
        runTar(tar, [`-x${format.compression}f`, archive, "--strip-components=1", "-C", absolute ? join(root, output) : output], root, env);
        assert.equal(await readFile(join(root, output, "payload.txt"), "utf8"), "vendored payload\n");
        assert.equal(existsSync(join(root, output, "outer")), false, "the leading CEF-style directory must be stripped");
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
