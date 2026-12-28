// GitHub-hosted builds always fetch the pinned CEF distribution. Only the static
// wrapper can come from the trusted main-branch warmer. The manifest detects
// stale or damaged files; it isn't an authentication mechanism.
import { createHash } from "node:crypto";
import { copyFileSync, lstatSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

// A custom toolchain file or flag can refer to mutable files outside the
// repository. Don't fingerprint its path or expose flag values in diagnostics.
const commonOverrides = [
	"CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "AR",
	"CMAKE_TOOLCHAIN_FILE", "CMAKE_GENERATOR", "CMAKE_GENERATOR_INSTANCE",
	"CMAKE_GENERATOR_PLATFORM", "CMAKE_GENERATOR_TOOLSET",
	"CMAKE_C_COMPILER_LAUNCHER", "CMAKE_CXX_COMPILER_LAUNCHER",
];
const windowsOverrides = new Set([...commonOverrides, "CL", "_CL_", "LINK", "_LINK_"]);
const macOverrides = new Set([...commonOverrides, "SDKROOT", "MACOSX_DEPLOYMENT_TARGET", "ARCHFLAGS"]);

export function hasWrapperOverrides(platform, env) {
	const windows = platform === "win";
	const overrides = windows ? windowsOverrides : macOverrides;
	return Object.keys(env).some(name => overrides.has(windows ? name.toUpperCase() : name) && env[name]);
}

// Bind the staged library to the actual selection in build.ts as well as
// the action's probe. Changes to unrelated build steps can still reuse it.
export function wrapperIdentity(key, version, recipe, cmake, vcvars) {
	const selection = createHash("sha256").update(JSON.stringify([recipe, cmake, vcvars])).digest("hex");
	return [key, version, recipe.generator, selection].join("/");
}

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
