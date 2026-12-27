// GitHub-hosted builds always fetch the pinned CEF distribution. Only the static
// wrapper can come from the trusted main-branch warmer. The manifest detects
// stale or damaged files; it isn't an authentication mechanism.
import { createHash } from "node:crypto";
import { copyFileSync, lstatSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

function digest(file) {
	const stat = lstatSync(file);
	if (!stat.isFile() || stat.size <= 8 || stat.size > 256 * 1024 * 1024) {
		throw new Error("Invalid CEF wrapper library");
	}
	const data = readFileSync(file);
	if (data.toString("latin1", 0, 8) !== "!<arch>\n") throw new Error("Invalid CEF static archive");
	return createHash("sha256").update(data).digest("hex");
}

export function stageWrapper(dir, identity, file) {
	const sha256 = digest(file);
	mkdirSync(dir, { recursive: true });
	copyFileSync(file, join(dir, "wrapper"));
	writeFileSync(join(dir, "manifest.json"), JSON.stringify({ identity, sha256 }));
}

export function restoreWrapper(dir, identity, file) {
	const archive = join(dir, "wrapper");
	try {
		const manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8"));
		if (identity !== manifest.identity || digest(archive) !== manifest.sha256) {
			throw new Error("CEF wrapper identity or checksum mismatch");
		}
	} catch (err) {
		console.warn("Ignoring invalid CEF wrapper cache:", err.message);
		return false;
	}
	mkdirSync(dirname(file), { recursive: true });
	copyFileSync(archive, file);
	console.log("Restored static CEF wrapper", identity);
	return true;
}
