import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

// Add observation only. Every original operation and its ordering is retained.
export function instrumentRust(source) {
  let result = source;
  function replaceOnce(before, after) {
    if (result.split(before).length !== 2) throw new Error(`Expected one instrumentation site: ${before.slice(0, 100)}`);
    result = result.replace(before, () => after);
  }
  replaceOnce('\twriteFileSync,', '\twriteFileSync,\n\tappendFileSync,');
  replaceOnce('async function verifyVendoredRust() {', `function rustProbePhase(phase: string, event: string, details: Record<string, unknown> = {}) {
\tconst line = JSON.stringify({ timestamp: new Date().toISOString(), pid: process.pid, phase, event, ...details });
\tconsole.log("RUST_PROBE " + line);
\tif (process.env.ELECTROBUN_RUST_PHASE_LOG) appendFileSync(process.env.ELECTROBUN_RUST_PHASE_LOG, line + "\\n");
}

async function verifyVendoredRust() {`);
  replaceOnce('\tconst versionOutput = runCaptured(PATH.rust.BIN, ["-vV"]);', `\trustProbePhase("rustc-vV", "start");
\tconst versionOutput = runCaptured(PATH.rust.BIN, ["-vV"]);
\trustProbePhase("rustc-vV", "finish", { versionOutput });`);
  replaceOnce('async function vendorRust() {', `async function vendorRust() {
\trustProbePhase("vendor-rust", "start", { runtime: process.versions, executable: process.execPath, arch: process.arch });`);
  replaceOnce('\t\tconsole.log(`Downloading Rust ${RUST_VERSION} for ${rustTriple}...`);', '\t\trustProbePhase("download", "start", { version: RUST_VERSION, host: rustTriple });\n\t\tconsole.log(`Downloading Rust ${RUST_VERSION} for ${rustTriple}...`);');
  replaceOnce('\t\tvalidateDownload(tempTarball, "rust");', `\t\trustProbePhase("download", "finish");
\t\trustProbePhase("validate-download", "start");
\t\tvalidateDownload(tempTarball, "rust");
\t\trustProbePhase("validate-download", "finish", { bytes: statSync(tempTarball).size });`);
  replaceOnce('\t\trunInherited(systemTarBinary(), ["-xJf", tempTarball, "-C", tempExtractDir]);', `\t\trustProbePhase("extract", "start", { executable: systemTarBinary() });
\t\trunInherited(systemTarBinary(), ["-xJf", tempTarball, "-C", tempExtractDir]);
\t\trustProbePhase("extract", "finish");`);
  replaceOnce('\t\t\tfor (const component of components) {', '\t\t\tfor (const component of components) {\n\t\t\t\trustProbePhase("component-copy", "start", { component });');
  replaceOnce('\t\t\t\t\tcpSync(join(componentDir, entry.name), join(rustDir, entry.name), {', '\t\t\t\t\trustProbePhase("entry-copy", "start", { component, entry: entry.name });\n\t\t\t\t\tcpSync(join(componentDir, entry.name), join(rustDir, entry.name), {');
  replaceOnce('\t\t\t\t\t\tforce: true,\n\t\t\t\t\t});\n\t\t\t\t}\n\t\t\t}', '\t\t\t\t\t\tforce: true,\n\t\t\t\t\t});\n\t\t\t\t\trustProbePhase("entry-copy", "finish", { component, entry: entry.name });\n\t\t\t\t}\n\t\t\t\trustProbePhase("component-copy", "finish", { component });\n\t\t\t}');
  replaceOnce('\t\tconsole.log("✓ Rust toolchain vendored successfully");', '\t\tconsole.log("✓ Rust toolchain vendored successfully");\n\t\trustProbePhase("vendor-rust", "finish");');
  replaceOnce('\t\tawait $`rm -f "${tempTarball}"`.catch(() => {});\n\t\tawait $`rm -rf "${tempExtractDir}"`.catch(() => {});', [
    '\t\trustProbePhase("cleanup-archive", "start");',
    '\t\tawait $`rm -f "${tempTarball}"`.catch(() => {});',
    '\t\trustProbePhase("cleanup-archive", "finish");',
    '\t\trustProbePhase("cleanup-extracted", "start");',
    '\t\tawait $`rm -rf "${tempExtractDir}"`.catch(() => {});',
    '\t\trustProbePhase("cleanup-extracted", "finish");',
  ].join('\n'));
  return result;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const dryRun = process.argv.includes('--check');
  const sourcePath = join(root, 'package/build.ts');
  const source = readFileSync(sourcePath, 'utf8');
  const patched = instrumentRust(source);
  if (!dryRun) {
    if (process.env.CI !== 'true' || process.platform !== 'win32') throw new Error('Runtime instrumentation is restricted to Windows CI');
    if (existsSync(join(root, 'package/vendors'))) throw new Error('Probe requires a fresh package/vendors directory; no cached vendors may be reused');
    const output = process.env.ELECTROBUN_RUST_PROBE_OUTPUT;
    if (!output) throw new Error('Missing probe output directory');
    mkdirSync(output, { recursive: true });
    // Install the exact proposed helper/tests only after the workflow compared
    // the original production helper and Rust inputs against the beta4 tag.
    const candidates = [
      ['windows-tar-candidate.mjs', 'windows-tar.mjs'],
      ['windows-tar-candidate.test.mjs', 'windows-tar.test.mjs'],
      ['windows-release-validation-candidate.test.mjs', 'windows-release-validation.test.mjs'],
    ].map(([candidate, target]) => {
      const contents = readFileSync(join(root, 'scripts/namespace-rust-probe', candidate));
      const destination = join(root, 'package/scripts', target);
      const previous = readFileSync(destination);
      return { candidate, target, destination, contents,
        sourceSha256: createHash('sha256').update(previous).digest('hex'),
        candidateSha256: createHash('sha256').update(contents).digest('hex') };
    });
    writeFileSync(join(output, 'instrumentation.json'), JSON.stringify({
      sourceSha256: createHash('sha256').update(source).digest('hex'),
      instrumentedSha256: createHash('sha256').update(patched).digest('hex'),
      sourceRevision: process.env.ELECTROBUN_RUST_SOURCE_SHA,
      probeRevision: process.env.GITHUB_SHA,
      vendorsInitiallyAbsent: true,
      archiveCapabilitiesSha256: createHash('sha256').update(readFileSync(join(root, '.github/actions/setup-windows-tar/archive-capabilities.test.mjs'))).digest('hex'),
      candidates: candidates.map(({ candidate, target, sourceSha256, candidateSha256 }) => ({ candidate, target, sourceSha256, candidateSha256 })),
    }, null, 2));
    for (const { destination, contents } of candidates) writeFileSync(destination, contents);
    writeFileSync(sourcePath, patched);
  }
  console.log(`Rust phase instrumentation ${dryRun ? 'validated without writing' : 'prepared'}.`);
}
