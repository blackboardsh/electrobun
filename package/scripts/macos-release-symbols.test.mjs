import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { stageMacSymbols } from "./macos-release-symbols.mjs";

for (const arch of ["arm64", "x86_64"]) {
  test("release symbols preserve the " + arch + " runtime and skip custom signatures", {
    skip: process.platform !== "darwin",
  }, (t) => {
    const root = mkdtempSync(join(tmpdir(), "Mac symbols "));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    const kit = join(root, "kit");
    const originals = join(root, "originals");
    mkdirSync(kit);
    const wrapper = join(kit, "libNativeWrapper.dylib");
    const signed = join(kit, "hop");
    const source = join(root, "fixture.c");
    const names = Array.from({ length: 256 }, (_, i) => "hidden_runtime_function_" + i);
    writeFileSync(source, names.map((name, i) => "static int " + name + "(void){return " + i + ";}").join("\n") +
      "\nint exported(void){return " + names.map(name => name + "()").join("+") + ";}");
    execFileSync("xcrun", ["clang", "-arch", arch, "-mmacosx-version-min=14", "-dynamiclib", "-Wl,-adhoc_codesign", source, "-o", wrapper]);
    const full = readFileSync(wrapper);
    for (const name of ["hop", "hop-ui", "libElectrobunCore.dylib"]) copyFileSync(wrapper, join(kit, name));
    execFileSync("codesign", ["-fs", "-", "-i", "org.example.keep", signed]);
    const custom = readFileSync(signed);
    // Intel release builds can arrive unsigned. The packager must leave
    // signing to the app bundler and retain the exact original for atos.
    const unsigned = join(kit, "hop-ui");
    execFileSync("codesign", ["--remove-signature", unsigned]);
    const unsignedFull = readFileSync(unsigned);
    const uuid = file => execFileSync("xcrun", ["dwarfdump", "--uuid", file], { encoding: "utf8" }).split(" ")[1];
    const unsignedId = uuid(unsigned);
    const nm = (file, ...flags) => execFileSync("xcrun", ["nm", ...flags, file], { encoding: "utf8" });
    const exports = nm(wrapper, "-gU");
    assert.match(exports, /_exported/);
    stageMacSymbols(kit, originals);
    const backup = join(originals, "libNativeWrapper.dylib");
    assert.deepEqual(readFileSync(backup), full);
    assert.match(nm(backup), /_hidden_runtime_function_1/);
    assert.doesNotMatch(nm(wrapper), /_hidden_runtime_function_1/);
    assert.equal(nm(wrapper, "-gU"), exports);
    assert.ok(readFileSync(wrapper).length < full.length);
    assert.deepEqual(readFileSync(signed), custom);
    assert.deepEqual(readFileSync(join(originals, "hop-ui")), unsignedFull);
    assert.equal(uuid(unsigned), unsignedId);
    assert.equal(nm(unsigned, "-gU"), exports);
    assert.doesNotMatch(execFileSync("xcrun", ["otool", "-l", unsigned], { encoding: "utf8" }), /LC_CODE_SIGNATURE/);
    if (arch === "x86_64") {
      assert.ok(readFileSync(unsigned).length < unsignedFull.length);
      assert.doesNotMatch(nm(unsigned), /hidden_runtime_function/);
    } else {
      assert.deepEqual(readFileSync(unsigned), unsignedFull);
    }
    // A renamed, linker-signed file also keeps its original identity.
    assert.deepEqual(readFileSync(join(kit, "libElectrobunCore.dylib")), full);
    assert.equal(readdirSync(kit).length, 4);
    assert.throws(() => stageMacSymbols(kit, originals), { code: "EEXIST" });
  });
}
