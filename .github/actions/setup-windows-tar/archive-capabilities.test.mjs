import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, delimiter } from "node:path";
import test from "node:test";
import { systemTarBinary } from "../../../package/scripts/windows-tar.mjs";

// Replacement-tool qualification added for the Namespace Windows rollout.
// This new Chinese absolute-path fixture belongs to setup; all preexisting
// product regressions remain in package/scripts/windows-tar.test.mjs.
// Independently encoded with Python's tarfile/lzma/bz2 standard libraries.
// Both archives contain outer/payload.txt with "vendored payload\n"; the
// extractor under test is not used to generate these fixtures.
const compressedFixtures = [
  { ext: "tar.xz", compression: "J", base64: "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AHJdADedStVTQEJENvJCxCCkvW1JhK9tO2f0Lc/fAD3Qr2Msn6cua5keYExa9zXIJBtDvwFLeW5gGL2KF35BbbpsCJqlKTGGnE91YYM7gZSVg43bsImpmJpyIetvokHbe8lsQlRwKdf6LiMyLvIGGsePXyiyAAAAAD611JGbiLU9AAGOAYBQAABOEGpbscRn+wIAAAAABFla" },
  { ext: "tar.bz2", compression: "j", base64: "QlpoOTFBWSZTWUwobgkAAHh9gMqQIABAAfUAAADmBd9gCAggAHUNU9Ifqg009RoGQ2oElE0aGmmg0AB9zAahA9yEIlxhWShY9AhgTaMH3uE5giLqhGu9UfkCUEhpMc9JNfSwPg2lv28wozOo1vy4E0kH4u5IpwoSCYUNwSA=" },
];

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

test("Windows native tar extracts independent xz and bzip2 fixtures with CEF component stripping", {
  skip: process.platform !== "win32",
}, async () => {
  assert.ok(process.env.ELECTROBUN_WINDOWS_TAR_BINARY, "replacement-tool qualification requires the explicit native tar override");
  const env = gitTarFirstEnvironment();
  const tar = systemTarBinary();
  const root = await mkdtemp(join(tmpdir(), "electrobun tar 用戶 é [fixture] "));
  try {
    for (const format of compressedFixtures) {
      const archive = join(root, `cold archive [fixture].${format.ext}`);
      await writeFile(archive, Buffer.from(format.base64, "base64"));
      for (const absolute of [false, true]) {
        const output = `${format.ext}-${absolute ? "absolute" : "relative"}`;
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
