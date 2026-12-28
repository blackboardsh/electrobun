import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { odinTemplateSdk } from "./odin-template-sdk.mjs";

function fixture(t) {
	const root = mkdtempSync(join(tmpdir(), "odin checkout "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const source = join(root, "src", "sdks", "odin", "electrobun.odin");
	const built = join(root, "dist", "odin-sdk");
	const file = join(built, "electrobun", "electrobun.odin");
	mkdirSync(dirname(source), { recursive: true });
	writeFileSync(source, "current");
	const resolve = ci => odinTemplateSdk(root, join(root, "scratch"), ci);
	return { built, file, resolve };
}

test("a clean checkout and a stale local devkit both exercise the current SDK", t => {
	const { file, resolve } = fixture(t);
	const read = path => readFileSync(join(path, "electrobun", "electrobun.odin"), "utf8");
	assert.equal(read(resolve(false)), "current");
	mkdirSync(dirname(file), { recursive: true });
	writeFileSync(file, "old SDK");
	assert.equal(read(resolve(false)), "current");
	assert.equal(readFileSync(file, "utf8"), "old SDK");
	assert.throws(() => resolve(true), /does not match/);
});

test("use the real staged kit when current and catch incomplete or mixed CI outputs", t => {
	const { built, file, resolve } = fixture(t);
	mkdirSync(dirname(file), { recursive: true });
	assert.throws(() => resolve(true), /does not match/);
	writeFileSync(file, "current");
	assert.equal(resolve(false), built);
	assert.equal(resolve(true), built);
	writeFileSync(join(dirname(file), "removed.odin"), "obsolete");
	assert.notEqual(resolve(false), built);
	assert.throws(() => resolve(true), /does not match/);
});
