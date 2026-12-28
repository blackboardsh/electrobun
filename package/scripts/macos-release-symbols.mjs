// Keep matching local symbols outside the shipped kit. Only operate on first-party
// linker-signed and unsigned Intel outputs, before Hutch signs the application.
import { execFileSync, spawnSync } from "node:child_process";
import { copyFileSync, lstatSync, mkdirSync, mkdtempSync, renameSync, rmSync } from "node:fs";
import { join } from "node:path";
import { deepStrictEqual, ok } from "node:assert/strict";

const targets = ["libNativeWrapper.dylib", "libElectrobunCore.dylib", "hop", "hop-ui"];

function identity(path) {
  const { stderr, status } = spawnSync("codesign", ["-dv", path], { encoding: "utf8" });
  let identifier = null;
  if (status === 0) {
    if (!stderr.includes("(adhoc,linker-signed)")) return null;
    identifier = /^Identifier=(.+)$/m.exec(stderr)?.[1];
    ok(identifier, "Missing linker signature identifier");
    execFileSync("codesign", ["--verify", "--strict", path]);
  } else {
    // Never infer an unsigned build from an arbitrary codesign failure.
    if (status !== 1 || stderr.trim() !== path + ": code object is not signed at all") return null;
    const commands = execFileSync("xcrun", ["otool", "-l", path], { encoding: "utf8" });
    if (commands.includes("LC_CODE_SIGNATURE")) return null;
  }
  const uuids = execFileSync("xcrun", ["dwarfdump", "--uuid", path], { encoding: "utf8" })
    .trim().split("\n");
  if (uuids.length !== 1) return null;
  const uuid = uuids[0].match(/^UUID: ([0-9A-F-]{36} \([^)]+\))/i)?.[1];
  ok(uuid, "Missing crash report UUID");
  if (!identifier && !uuid.endsWith("(x86_64)")) return null;
  const symbols = execFileSync("xcrun", ["nm", "-gU", path], { encoding: "utf8", maxBuffer: 16 << 20 });
  return { identifier, uuid, symbols };
}

export function stageMacSymbols(dist, originals) {
  mkdirSync(originals); // Never overwrite symbols from a different release.
  const scratch = mkdtempSync(join(dist, ".symbols-"));
  try {
    for (const name of targets) {
      const input = join(dist, name);
      const before = lstatSync(input);
      ok(before.isFile(), "Expected regular release binary " + name);
      const original = join(originals, name);
      copyFileSync(input, original);
      const expected = identity(original);
      // Apple strip uses the filename as the new linker identifier.
      if (!expected || (expected.identifier && expected.identifier !== name)) {
        console.log("Keeping original signature on " + name);
        continue;
      }
      const staged = join(scratch, name);
      copyFileSync(input, staged);
      execFileSync("xcrun", ["strip", "-S", "-x", staged]);
      deepStrictEqual(identity(staged), expected, "Signature identity, UUID or exported addresses changed for " + name);
      const saved = before.size - lstatSync(staged).size;
      if (saved > 0) {
        renameSync(staged, input);
        console.log(name, expected.uuid, "removed", saved, "bytes of local symbols");
      }
    }
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}
