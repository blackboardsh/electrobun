// Only first-party, fully linked Linux outputs, before app/installer payloads
// or signatures are attached. Keep exact originals outside the release kit.
import { deepStrictEqual, ok } from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync, constants, copyFileSync, linkSync, lstatSync, mkdirSync, mkdtempSync,
  readFileSync, realpathSync, renameSync, rmSync, writeFileSync,
} from "node:fs";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { pathToFileURL } from "node:url";

const targets = [
  ["libNativeWrapper.so", "--strip-unneeded"],
  ["libNativeWrapper_cef.so", "--strip-unneeded"],
  ["extractor", "--strip-debug"],
  ["headless-installer", "--strip-debug"],
];
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const u64 = (bytes, offset) => Number(bytes.readBigUInt64LE(offset));

// ELF64 little-endian only. Compare program headers and all allocated section
// contents, including dynamic symbols/strings, versions, dependencies, unwind
// and relocation data. Notes cover build IDs even outside a loadable segment.
function runtime(bytes, arch) {
  ok(bytes.subarray(0, 7).toString("hex") === "7f454c46020101" && bytes.length >= 64, "Expected ELF64 LE");
  const type = bytes.readUInt16LE(16);
  ok(type === 2 || type === 3, "Expected a linked ELF executable or shared object");
  ok(bytes.readUInt16LE(18) === (arch === "x64" ? 62 : 183), "Wrong ELF machine for " + arch);
  const range = (offset, size) => {
    ok(offset + size <= bytes.length, "ELF data outside the file");
    return bytes.subarray(offset, offset + size);
  };
  const programs = bytes.readUInt16LE(56);
  const count = bytes.readUInt16LE(60);
  const table = u64(bytes, 40);
  const strings = bytes.readUInt16LE(62);
  ok(bytes.readUInt16LE(52) === 64 && bytes.readUInt16LE(54) === 56 && bytes.readUInt16LE(58) === 64 &&
    programs && count && strings && strings < count, "Unsupported ELF tables");
  ok(table + count * 64 === bytes.length, "Expected an unpackaged ELF without a trailing payload");
  const headers = range(u64(bytes, 32), programs * 56);
  const section = i => range(table + 64 * i, 64);
  const contents = sh => range(u64(sh, 24), u64(sh, 32));
  const names = contents(section(strings));
  const sections = [];
  for (let i = 1; i < count; i++) {
    const sh = section(i);
    const kind = sh.readUInt32LE(4);
    if (!(sh[8] & 2) && kind !== 7) continue; // SHF_ALLOC or SHT_NOTE
    const start = sh.readUInt32LE(0);
    const end = names.indexOf(0, start);
    ok(end > start, "Missing ELF section name");
    const name = names.toString("latin1", start, end);
    // Section-name offsets move when the section string table is compacted.
    // NOBITS occupies virtual memory only, so its file offset is immaterial.
    const metadata = Buffer.from(sh.subarray(4));
    if (kind === 8) metadata.fill(0, 20, 28);
    sections.push([name, metadata.toString("hex"), kind === 8 ? null : digest(contents(sh))]);
  }
  ok(sections.some(([name]) => name === ".text") && sections.some(([name]) => name === ".dynamic"),
    "Missing ELF runtime sections");
  const header = Buffer.from(range(0, 64));
  header.fill(0, 40, 48).fill(0, 60, 64); // e_shoff, e_shnum and e_shstrndx
  return { header: header.toString("hex"), programs: digest(headers), sections };
}

function regular(path) {
  const stat = lstatSync(path);
  ok(stat.isFile() && !(stat.mode & 0o7000), "Expected an ordinary release file: " + basename(path));
  return stat;
}

export function stageLinuxSymbols(dist, originals, { arch = process.arch, run = execFileSync, replace = renameSync } = {}) {
  ok(arch === "arm64" || arch === "x64", "Unsupported Linux architecture");
  const strip = arch === process.arch ? "strip" : arch === "arm64" ? "aarch64-linux-gnu-strip" : "x86_64-linux-gnu-strip";
  const root = realpathSync(dist);
  const backup = join(realpathSync(dirname(originals)), basename(originals));
  ok(relative(root, backup).startsWith(".." + sep), "Store original symbols outside the release kit");
  mkdirSync(backup, { mode: 0o700 }); // Never overwrite an earlier set.
  const scratch = mkdtempSync(join(root, ".elf-symbols-"));
  const files = [];
  const changed = [];
  try {
    for (const [name, flag] of targets) {
      const input = join(root, name);
      const original = join(backup, name);
      const staged = join(scratch, name);
      const mode = regular(input).mode & 0o777;
      copyFileSync(input, original, constants.COPYFILE_EXCL);
      chmodSync(original, mode);
      const before = readFileSync(original);
      const expected = runtime(before, arch);
      copyFileSync(original, staged, constants.COPYFILE_EXCL);
      run(strip, [flag, staged]);
      regular(staged);
      chmodSync(staged, mode);
      const after = readFileSync(staged);
      deepStrictEqual(runtime(after, arch), expected, "ELF runtime changed for " + name);
      const smaller = after.length < before.length;
      const originalSha256 = digest(before);
      files.push({ name, originalBytes: before.length, bytes: smaller ? after.length : before.length,
        originalSha256, sha256: smaller ? digest(after) : originalSha256 });
      if (smaller) linkSync(input, staged + ".old");
    }
    const manifest = join(backup, "manifest.json");
    writeFileSync(manifest + ".tmp", JSON.stringify({ arch, files }, null, 2) + "\n", { flag: "wx" });
    // Keep the original inode locally for rollback, including on cross-device
    // symbol archives. No member is replaced until the whole set has passed.
    for (const file of files) {
      if (file.bytes === file.originalBytes) continue;
      replace(join(scratch, file.name), join(root, file.name));
      changed.push(file.name);
    }
    renameSync(manifest + ".tmp", manifest);
    return files;
  } catch (error) {
    for (const name of changed.reverse()) renameSync(join(scratch, name + ".old"), join(root, name));
    throw error;
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [dist, originals, arch] = process.argv.slice(2);
  ok(dist && originals && process.argv.length <= 5, "Usage: node linux-release-symbols.mjs DIST ORIGINALS [x64|arm64]");
  console.log(JSON.stringify(stageLinuxSymbols(dist, originals, { arch })));
}
