import { createHash } from "node:crypto";
import { lstatSync, readFileSync, readdirSync, readlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** Keep the ordinary lifecycle unchanged unless the macOS mode is explicit. */
export function parseMacosExpandedMode(args, platform = process.platform) {
	let expanded = false;
	const remaining = [];
	for (const arg of args) {
		if (arg.startsWith("--macos-expanded=")) throw new Error("use --macos-expanded without a value");
		if (arg !== "--macos-expanded") { remaining.push(arg); continue; }
		if (expanded) throw new Error("--macos-expanded must be selected only once");
		if (platform !== "darwin") throw new Error("--macos-expanded requires macOS");
		expanded = true;
	}
	return { expanded, args: remaining };
}

/** Compare payload bytes, modes, and links without following framework links. */
export function snapshotMacosBundle(root) {
	const entries = [];
	function visit(path, relative) {
		const stat = lstatSync(path);
		const entry = { path: relative, mode: stat.mode & 0o7777 };
		if (stat.isSymbolicLink()) entries.push({ ...entry, kind: "symlink", target: readlinkSync(path) });
		else if (stat.isFile()) entries.push({ ...entry, kind: "file", sha256: createHash("sha256").update(readFileSync(path)).digest("hex") });
		else if (stat.isDirectory()) {
			entries.push({ ...entry, kind: "directory" });
			for (const name of readdirSync(path).sort()) visit(join(path, name), relative === "." ? name : `${relative}/${name}`);
		} else throw new Error(`unsupported bundle entry: ${path}`);
	}
	visit(root, ".");
	return entries;
}

export function expandedLifecycleUpdatePlan(expanded) {
	return expanded ? {
		first: { expectedDownloadPath: "full", expectsBaseline: false },
		second: { expectedDownloadPath: "patch", expectedChecksumStatus: 200 },
		publishFinal: {},
	} : {
		first: { expectedDownloadPath: "patch", expectsBaseline: true },
		second: { expectedDownloadPath: "full", expectedChecksumStatus: 404 },
		publishFinal: { includePatch: false, includeIntegrity: false },
	};
}

/** Run the same generated postWrap hook for both main-process backends. */
export function writeExpandedPostWrapHook(projectRoot, version) {
	const path = join(projectRoot, "src", "post-wrap.ts");
	writeFileSync(path, `
import { writeFileSync } from "node:fs";
import { join } from "node:path";
const bundle = process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH;
if (!bundle) throw new Error("expanded postWrap bundle path missing");
writeFileSync(join(bundle, "Contents", "Resources", "expanded-post-wrap.txt"), ${JSON.stringify(`${version}\n`)});
`, "utf8");
	return path;
}
