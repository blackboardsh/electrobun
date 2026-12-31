// Local equivalent of the release jobs. Prepare a clean copy so generating
// declarations and syncing the README never changes the working tree.
import { execFileSync } from "node:child_process";
import { copyFileSync, cpSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { buildSdkTypes } from "./build-sdk-types.mjs";
import { npmInvocation } from "./check-published-bootstrap.mjs";
import { syncBootstrapReadme } from "./sync-bootstrap-readme.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));

export function packBootstrap(destination = process.cwd()) {
	const temporary = mkdtempSync(join(tmpdir(), "electrobun-npm-"));
	try {
		const staged = join(temporary, "npm/electrobun");
		const source = join(root, "npm/electrobun");
		cpSync(source, staged, {
			recursive: true,
			filter: path => path !== join(source, "types") && path !== join(source, "node_modules"),
		});
		copyFileSync(join(root, "README.md"), join(temporary, "README.md"));
		syncBootstrapReadme(temporary);
		buildSdkTypes(staged);
		const npm = npmInvocation(["pack", "--json", "--ignore-scripts"]);
		const output = execFileSync(npm.command, npm.args, {
			cwd: staged,
			encoding: "utf8",
			env: { ...process.env, npm_config_pack_destination: resolve(destination) },
			timeout: 30_000,
		});
		return JSON.parse(output)[0];
	} finally {
		rmSync(temporary, { recursive: true, force: true });
	}
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	console.log(packBootstrap(process.argv[2]).filename);
}
