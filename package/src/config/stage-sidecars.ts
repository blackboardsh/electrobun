import {
	chmodSync, constants, copyFileSync, lstatSync, mkdirSync, mkdtempSync,
	readdirSync, realpathSync, renameSync, rmSync, writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { assertSidecarArchitecture } from "./sidecar-architecture";
import {
	createSidecarManifest, planSidecars,
	type SidecarArtifact, type SidecarConfig, type SidecarTarget,
} from "./sidecars";

function directory(path: string) {
	if (!lstatSync(path).isDirectory()) throw new Error(`Expected a directory, not a link: ${path}`);
	return path;
}

/** Locate Hutch's completed inner bundle before signing and update packaging. */
export function findSidecarResources(buildDir: string, target: SidecarTarget): string {
	const candidates: string[] = [];
	const mac = target.startsWith("macos-");
	const launcher = target.startsWith("win-") ? "launcher.exe" : "launcher";
	for (const entry of readdirSync(buildDir, { withFileTypes: true })) {
		if (!entry.isDirectory() || (mac && !entry.name.endsWith(".app"))) continue;
		const root = join(buildDir, entry.name, mac ? "Contents" : "");
		const bin = join(root, mac ? "MacOS" : "bin");
		const resources = join(root, "Resources");
		if (lstatSync(root, { throwIfNoEntry: false })?.isDirectory() &&
			lstatSync(bin, { throwIfNoEntry: false })?.isDirectory() &&
			lstatSync(join(bin, launcher), { throwIfNoEntry: false })?.isFile() &&
			lstatSync(resources, { throwIfNoEntry: false })?.isDirectory()) {
			candidates.push(resources);
		}
	}
	if (candidates.length !== 1) throw new Error(`Expected one ${target} bundle in ${buildDir}, found ${candidates.length}`);
	return candidates[0]!;
}

// planSidecars has rejected absolute paths, backslashes and dot segments.
// Check every component here too so a link cannot redirect the copy.
function childDirectory(root: string, relative: string) {
	let current = root;
	for (const part of relative.split("/")) current = directory(join(current, part));
	return current;
}

function stageFile(root: string, output: string, relative: string, target?: SidecarTarget) {
	childDirectory(root, dirname(relative));
	const source = join(root, relative);
	const stat = lstatSync(source);
	if (!stat.isFile()) throw new Error(`Expected a regular sidecar file: ${source}`);
	const executable = (stat.mode & 0o111) !== 0;
	if (target && !target.startsWith("win-") && process.platform !== "win32" && !executable) {
		throw new Error(`Missing sidecar executable permission: ${source}`);
	}
	const dest = join(output, relative);
	mkdirSync(dirname(dest), { recursive: true });
	copyFileSync(source, dest, constants.COPYFILE_EXCL);
	if (process.platform !== "win32") chmodSync(dest, target || executable ? 0o755 : 0o644);
	if (target) assertSidecarArchitecture(dest, target);
	return lstatSync(dest).size;
}

/**
 * Explicit build-time adapter for standalone vendor executables. Resources must
 * belong to a freshly wrapped bundle. Never overlay old or user-copied files.
 * Byte counts are uncompressed payloads before code signing.
 */
export function stageBinarySidecars(options: {
	projectRoot: string;
	resourcesDir: string;
	target: SidecarTarget;
	multiTarget?: boolean;
	sidecars: Record<string, SidecarConfig> | undefined;
}) {
	const { projectRoot, resourcesDir, target, sidecars, multiTarget } = options;
	const plans = planSidecars(sidecars, target, multiTarget);
	if (Object.keys(plans).length === 0) return undefined;

	const root = directory(realpathSync(projectRoot));
	const dest = join(directory(resourcesDir), "sidecars");
	if (lstatSync(dest, { throwIfNoEntry: false })) throw new Error(`Sidecar destination exists: ${dest}`);
	const stage = mkdtempSync(join(resourcesDir, ".sidecars-"));
	try {
		const artifacts: Record<string, SidecarArtifact> = Object.create(null);
		const helperBytes: Record<string, number> = Object.create(null);
		for (const [name, plan] of Object.entries(plans)) {
			if (plan.runtime !== "binary") throw new Error(`${name} requires a ${plan.runtime} build adapter`);
			const source = childDirectory(root, plan.root);
			const output = join(stage, name);
			let bytes = stageFile(source, output, plan.binary, target);
			for (const file of plan.files) bytes += stageFile(source, output, file);
			helperBytes[name] = bytes;
			artifacts[name] = { executable: `${name}/${plan.binary}` };
		}
		const manifest = createSidecarManifest(target, plans, artifacts)!;
		const json = JSON.stringify(manifest) + "\n";
		const manifestBytes = Buffer.byteLength(json);
		if (manifestBytes > 1024 * 1024) throw new Error("Sidecar manifest exceeds the supervisor limit of 1 MiB");
		const totalBytes = Object.values(helperBytes).reduce((sum, n) => sum + n, manifestBytes);
		writeFileSync(join(stage, "sidecars.json"), json, { flag: "wx" });
		if (process.platform !== "win32") chmodSync(stage, 0o755);
		renameSync(stage, dest);
		return { manifest, manifestBytes, helperBytes, totalBytes };
	} catch (error) {
		rmSync(stage, { recursive: true, force: true });
		throw error;
	}
}
