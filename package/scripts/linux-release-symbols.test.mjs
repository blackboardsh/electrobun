import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  chmodSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync,
  renameSync, rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import test from "node:test";
import { stageLinuxSymbols } from "./linux-release-symbols.mjs";

const names = ["libNativeWrapper.so", "libNativeWrapper_cef.so", "extractor", "headless-installer"];
const hash = bytes => createHash("sha256").update(bytes).digest("hex");

// Synthetic ELF64 with stable loadable bytes and movable section names/table.
// The injected strip command can perturb one field without a local toolchain.
const fields = [".text", ".dynamic", ".dynstr", ".dynsym", ".gnu.version", ".note.gnu.build-id"];
function elf(arch, debug) {
  const table = debug ? 1024 : 512;
  const sections = [...fields, ".bss", ...(debug ? [".debug_info"] : []), ".shstrtab"];
  const buf = Buffer.alloc(table + 64 * (sections.length + 1));
  const u64 = (at, value) => buf.writeBigUInt64LE(BigInt(value), at);
  buf.write("7f454c46020101", "hex");
  buf.writeUInt16LE(3, 16);
  buf.writeUInt16LE(arch === "x64" ? 62 : 183, 18);
  buf.writeUInt32LE(1, 20);
  u64(32, 64);
  u64(40, table);
  [64, 56, 1, 64, sections.length + 1, sections.length].forEach((n, i) => buf.writeUInt16LE(n, 52 + 2 * i));
  buf.writeUInt32LE(1, 64); // PT_LOAD
  buf.writeUInt32LE(5, 68);
  u64(96, 320);
  u64(104, 336);
  const strings = "\0" + sections.toReversed().join("\0") + "\0";
  buf.write(strings, 336);
  for (const [i, name] of sections.entries()) {
    const sh = table + (i + 1) * 64;
    const offset = name === ".shstrtab" ? 336 : name === ".debug_info" ? 512 : 128 + 32 * i;
    buf.writeUInt32LE(strings.indexOf(name), sh);
    buf.writeUInt32LE([1, 6, 3, 11, 0x6fffffff, 7, 8][i] ?? (name === ".shstrtab" ? 3 : 1), sh + 4);
    if (i <= fields.length) {
      u64(sh + 8, i === 0 ? 6 : 2);
      u64(sh + 16, offset);
    }
    u64(sh + 24, offset);
    u64(sh + 32, name === ".shstrtab" ? strings.length : name === ".debug_info" ? 512 : 16);
    if (i < fields.length) buf.fill(i + 1, offset, offset + 16);
  }
  return buf;
}

function kit(t, arch = "x64") {
  const root = mkdtempSync(join(tmpdir(), "ELF symbols "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const dist = join(root, "release kit");
  const originals = join(root, "symbols");
  mkdirSync(dist);
  const before = elf(arch, true);
  const after = elf(arch, false);
  for (const name of names) writeFileSync(join(dist, name), before);
  function run(command, [flag, path]) {
    assert.equal(command, arch === process.arch ? "strip" : arch === "arm64" ? "aarch64-linux-gnu-strip" : "x86_64-linux-gnu-strip");
    assert.equal(flag, basename(path).endsWith(".so") ? "--strip-unneeded" : "--strip-debug");
    assert.deepEqual(readFileSync(path), before);
    writeFileSync(path, after);
  }
  function intact() {
    assert.deepEqual(readdirSync(dist).sort(), names.toSorted());
    for (const name of names) assert.deepEqual(readFileSync(join(dist, name)), before);
  }
  return { dist, originals, before, after, run, intact };
}

for (const arch of ["arm64", "x64"]) {
  test("verified " + arch + " symbols stay outside the kit and preserve file modes", t => {
    const { dist, originals, before, after, run } = kit(t, arch);
    for (const name of names) chmodSync(join(dist, name), 0o751);
    const files = stageLinuxSymbols(dist, originals, { arch, run(command, args) {
      run(command, args);
      chmodSync(args[1], 0o600);
    } });
    assert.deepEqual(JSON.parse(readFileSync(join(originals, "manifest.json"))), { arch, files });
    assert.deepEqual(readdirSync(dist).sort(), names.toSorted());
    assert.deepEqual(files.map(file => file.name), names);
    for (const file of files) {
      assert.deepEqual(readFileSync(join(originals, file.name)), before);
      assert.deepEqual(readFileSync(join(dist, file.name)), after);
      if (process.platform !== "win32") assert.equal(lstatSync(join(dist, file.name)).mode & 0o777, 0o751);
      assert.equal(file.sha256, hash(after));
      assert.equal(file.originalSha256, hash(before));
      assert.equal(file.originalBytes - file.bytes, before.length - after.length);
    }
    assert.throws(() => stageLinuxSymbols(dist, originals, { arch, run }), { code: "EEXIST" });
  });
}

for (const [what, offset] of [
  ["machine", 18], ["entry point", 24], ["program headers", 68], ["allocated section size", 512 + 64 + 32],
  ...fields.map((name, i) => [name, 128 + 32 * i]),
]) {
  test("rejects changed " + what + " in the last candidate before replacing any output", t => {
    const { dist, originals, after, run, intact } = kit(t);
    assert.throws(() => stageLinuxSymbols(dist, originals, { arch: "x64", run(command, args) {
      run(command, args);
      if (basename(args[1]) === names.at(-1)) {
        after[offset] ^= 1;
        writeFileSync(args[1], after);
      }
    } }), /ELF runtime changed|Wrong ELF machine/);
    intact();
  });
}

test("no reduction leaves the existing files in place", t => {
  const { dist, originals, intact } = kit(t);
  const files = stageLinuxSymbols(dist, originals, { arch: "x64", run() {}, replace: assert.fail });
  for (const file of files) assert.equal(file.originalSha256, file.sha256);
  intact();
});

test("a failed tool or replacement never leaves a partially stripped kit", t => {
  for (const operation of ["strip", "replace"]) {
    const { dist, originals, run, intact } = kit(t);
    let count = 0;
    const fail = fn => (...args) => {
      if (++count === 3) throw new Error("fixture failure");
      fn(...args);
    };
    assert.throws(() => stageLinuxSymbols(dist, originals, { arch: "x64",
      run: operation === "strip" ? fail(run) : run,
      replace: operation === "replace" ? fail(renameSync) : renameSync,
    }), /fixture failure/);
    assert.throws(() => readFileSync(join(originals, "manifest.json")), { code: "ENOENT" });
    intact();
  }
});

test("refuses nested backups, symlinks and appended installer payloads", { skip: process.platform === "win32" }, t => {
  const { dist, originals, before } = kit(t);
  const options = { arch: "x64", run: assert.fail };
  assert.throws(() => stageLinuxSymbols(dist, join(dist, "symbols"), options), /outside/);
  const path = join(dist, names[0]);
  rmSync(path);
  symlinkSync(names[1], path);
  assert.throws(() => stageLinuxSymbols(dist, originals, options), /ordinary/);
  rmSync(path);
  writeFileSync(path, Buffer.concat([before, Buffer.from("archive")]));
  assert.throws(() => stageLinuxSymbols(dist, originals + "-2", options), /trailing payload/);
});
