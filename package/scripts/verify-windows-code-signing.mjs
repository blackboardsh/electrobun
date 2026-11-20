#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, lstatSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { extname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { findWindowsSignTool, isPortableExecutable, windowsSigningTargets } from "./windows-signing-test.mjs";

// Also guards release CI against an older Hutch silently ignoring new options.
export function verifyWindowsCodeSigning(paths, { requireTimestamp = true } = {}) {
	assert.equal(process.platform, "win32", "Authenticode verification requires Windows");
	const tool = findWindowsSignTool();
	const targets = [...new Set(paths.flatMap(path => {
		const absolute = resolve(path);
		const stat = lstatSync(absolute);
		assert.ok(!stat.isSymbolicLink(), `Refusing signing verification through a symlink: ${absolute}`);
		return stat.isDirectory() ? windowsSigningTargets(absolute) : isPortableExecutable(absolute) ? [absolute] : [];
	}))];
	assert.ok(targets.length > 0, "No Windows PE binaries found to verify");
	const temporary = mkdtempSync(join(tmpdir(), "electrobun-signature-verification-"));
	try {
		for (const [index, target] of targets.entries()) {
			let path = target;
			if (![".exe", ".dll"].includes(extname(target).toLowerCase())) {
				path = join(temporary, `${index}.exe`);
				copyFileSync(target, path);
			}
			const result = spawnSync(tool, ["verify", "/pa", "/all", ...(requireTimestamp ? ["/tw"] : []), path], {
				encoding: "utf8", windowsHide: true, timeout: 120_000,
			});
			assert.ifError(result.error);
			assert.equal(result.status, 0, `Invalid ${requireTimestamp ? "or untimestamped " : ""}signature: ${target}\n${result.stdout}\n${result.stderr}`);
		}
		console.log(`Verified Authenticode signatures on ${targets.length} Windows binaries`);
		return targets;
	} finally {
		rmSync(temporary, { recursive: true, force: true });
	}
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	assert.ok(process.argv.length > 2, "Usage: node verify-windows-code-signing.mjs <file-or-directory> [...]");
	verifyWindowsCodeSigning(process.argv.slice(2));
}
