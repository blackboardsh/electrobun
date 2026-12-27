import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { analyzeInputs } from "./test-impact.mjs";

function fixture(t, files) {
	const root = mkdtempSync(join(tmpdir(), "native impact "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const git = (...args) => execFileSync("git", ["-c", "user.name=test", "-c", "user.email=test@example.com",
		"-c", "commit.gpgsign=false", "-c", "core.autocrlf=false", ...args], { cwd: root, encoding: "utf8" }).trim();
	git("init", "-q");
	const put = (name, text) => {
		const file = join(root, name);
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, text);
	};
	for (const [name, text] of Object.entries(files)) put(name, text);
	git("add", ".");
	git("commit", "-qm", "base");
	return { root, git, put };
}

const native = "package/src/native/";
const wrapper = native + "linux/nativeWrapper.cpp";
const relevant = native + "shared/relevant.h";
const unrelated = native + "shared/unrelated.h";

test("batch predictions isolate each input on the requested commit, including from package cwd", t => {
	const { root, git, put } = fixture(t, {
		[wrapper]: '#include "../shared/relevant.h"', [relevant]: "", [unrelated]: "",
	});
	const revision = git("rev-parse", "HEAD");
	put(wrapper, '#include "../shared/unrelated.h"');
	git("commit", "-qam", "new consumer");
	const batch = analyzeInputs(join(root, "package"), revision, [unrelated, relevant, relevant]);
	assert.equal(batch.revision, revision);
	assert.equal(batch.reports.size, 2);
	assert.deepEqual(batch.reports.get(unrelated).recommendations, []);
	assert.ok(batch.reports.get(unrelated).fallback.length);
	const result = batch.reports.get(relevant);
	assert.equal(result.head, revision);
	assert.deepEqual(result.changed, [relevant]);
	assert.deepEqual(result.recommendations.find(s => s.platform === "linux" && s.suite === "test:vm").chain,
		[relevant, wrapper]);
	assert.equal(result.requiredCoverage, "full");
});
