// Run from a Linux X11 desktop with HUTCH_ELECTROBUN_DEVKIT_ROOT set.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, realpathSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// These dictionaries and annotations are specific to the pinned Chromium
// writer. Check the published file after the host and its renderer have quit.
export function verifyPDF(pdf) {
  assert.ok(/^%PDF-\d\.\d\b/.test(pdf) && /%%EOF\s*$/.test(pdf), "Expected a complete PDF envelope");
  assert.ok(/\/Type\s*\/Pages\b/.test(pdf) && /\/Count\s+2\b/.test(pdf), "Expected a two-page tree");
  assert.equal(pdf.match(/\/Type\s*\/Page\b/g)?.length, 2, "Expected two pages");
  assert.equal(pdf.match(/\/MediaBox\s*\[\s*0\s+0\s+360\s+504\s*\]/g)?.length, 2,
    "Both PDF pages must be 360 by 504 points");
  for (const page of ["one", "two"]) {
    assert.ok(pdf.includes("views://fixture/sdk-final-" + page), "Missing print annotation " + page);
  }
}

if (import.meta.main ?? (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url))) {
  assert.equal(process.platform, "linux");
  assert.ok(process.env.DISPLAY && process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT, "Expected X11 and a release devkit");
  const dir = mkdtempSync(resolve(tmpdir(), "electrobun-sdk-pdf-"));
  const path = join(dir, "recreated.pdf");
  console.log("[sdk-pdf] Destination", path);
  const runner = fileURLToPath(new URL("../../scripts/test-native-rpc.mjs", import.meta.url));
  execFileSync(process.execPath, [runner], {
    stdio: "inherit",
    env: { ...process.env, GDK_BACKEND: "x11", ELECTROBUN_NATIVE_RPC_MAINS: "bun",
      ELECTROBUN_NATIVE_RPC_RENDERERS: "cef", ELECTROBUN_NATIVE_RPC_CEF_PDF: path },
  });
  const { size } = statSync(path);
  assert.ok(size > 0 && size <= 1024 * 1024, `Unexpected two-page PDF size: ${size}`);
  verifyPDF(readFileSync(path, "latin1"));
  console.log(`[sdk-pdf] PASS bun-cef: ${size} bytes, two 360x504 pt pages, both recreated-view annotations`);
  if (process.env.ELECTROBUN_NATIVE_RPC_KEEP !== "1") rmSync(dir, { recursive: true });
}
