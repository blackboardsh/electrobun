// Select an earlier successful tag in this commit's history. A workflow
// dispatch may test a different tag than its own head, so it is ineligible.
import { spawnSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { plan } from "./test-impact.mjs";

export function forecast(cwd, runs, head) {
	const sha = value => typeof value === "string" && /^[a-f0-9]{40}$/.test(value);
	if (!sha(head) || !Array.isArray(runs?.workflow_runs)) throw Error("Expected a full commit SHA and release workflow runs");
	const candidates = runs.workflow_runs.filter(run =>
		run.path === ".github/workflows/release.yml" && run.event === "push" &&
		run.status === "completed" && run.conclusion === "success" && /^v\d/.test(run.head_branch) &&
		Number.isSafeInteger(run.run_number) && sha(run.head_sha) && run.head_sha !== head);
	for (const { head_sha: base } of candidates.sort((a, b) => b.run_number - a.run_number)) {
		const check = spawnSync("git", ["merge-base", "--is-ancestor", base, head], { cwd, stdio: "ignore" });
		if (check.status === 1) continue;
		// Missing objects or a broken checkout must never produce a claim
		// about a more distant baseline.
		if (check.status !== 0) break;
		const result = plan(cwd, base, head);
		return result.base === base && result.head === head ? result : null;
	}
	return null;
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
	const report = forecast(process.cwd(), JSON.parse(readFileSync(0, "utf8")), process.argv[2]);
	if (report) console.log(JSON.stringify(report, null, 2));
	else console.error("No comparable full release available. Retain full validation without scoring a forecast.");
}
