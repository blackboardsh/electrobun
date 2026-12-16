// Keep native process control in the existing Template QA runner.
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { spawnSync } from "node:child_process";

const version = JSON.parse(readFileSync(".hutch/devkit/package.json", "utf8")).version;
if (!/^\d+\.\d+\.\d+(?:-[\w.-]+)?$/.test(version)) throw Error("Missing devkit version");
const root = resolve(".qa", version);
const runner = process.env.HOP_QA_RUNNER ? resolve(process.env.HOP_QA_RUNNER) : join(root, "dashboard");

function run(cwd: string, args: string[]) {
	const child = spawnSync(process.env.HUTCH_LAUNCHER_PATH || "hutch", args, {
		cwd, stdio: "inherit", env: { ...process.env, ELECTROBUN_QA_HOP_ONLY: "1" },
	});
	if (child.error) throw child.error;
	if (child.status !== 0) process.exit(child.status ?? 1);
}

if (!process.env.HOP_QA_RUNNER && !existsSync(runner)) {
	mkdirSync(root, { recursive: true });
	run(root, ["electrobun", "init", "dashboard", "--template=all", ...(version.includes("-") ? ["--beta"] : [])]);
}
if (!readFileSync(join(runner, "src/bun/index.ts"), "utf8").includes("ELECTROBUN_QA_HOP_ONLY"))
	throw Error("This release of Template QA predates the Spark catalog. Use a matching HOP_QA_RUNNER.");
run(runner, ["run", "dev"]);
