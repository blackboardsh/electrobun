import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { missingBsdiffPackageFiles, stageBsdiffPackage } from "./bsdiff-package.mjs";

function fixture(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-bsdiff-package-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const source = join(root, "vendor");
	const destination = join(root, "dist");
	mkdirSync(source);
	mkdirSync(destination);
	return { source, destination };
}

test("Linux ARM rejects an old or incomplete cached producer before staging", (t) => {
	const { source, destination } = fixture(t);
	for (const filename of ["bsdiff", "bspatch"]) writeFileSync(join(source, filename), filename);
	assert.deepEqual(missingBsdiffPackageFiles(source, "linux", "arm64"), ["LICENSE.libsais", "LICENSE.openmp"]);
	writeFileSync(join(source, "LICENSE.libsais"), "libsais notice");
	writeFileSync(join(source, "LICENSE.openmp"), "");
	assert.deepEqual(missingBsdiffPackageFiles(source, "linux", "arm64"), ["LICENSE.openmp"]);
	assert.throws(() => stageBsdiffPackage(source, destination, "linux", "arm64"), /LICENSE\.openmp/);
	assert.deepEqual(readdirSync(destination), []);
	rmSync(join(source, "LICENSE.openmp"));
	mkdirSync(join(source, "LICENSE.openmp"));
	assert.deepEqual(missingBsdiffPackageFiles(source, "linux", "arm64"), ["LICENSE.openmp"]);
});

for (const platform of ["linux", "macos", "win"]) {
	for (const arch of ["arm64", "x64"]) {
		test(`stages ${platform}-${arch} binaries and their linked-library notices`, (t) => {
			const { source, destination } = fixture(t);
			const extension = platform === "win" ? ".exe" : "";
			const expected = [`bsdiff${extension}`, `bspatch${extension}`, "LICENSE.libsais"];
			if (platform === "linux" && arch === "arm64") expected.push("LICENSE.openmp");
			for (const filename of expected) writeFileSync(join(source, filename), `contents of ${filename}`);
			assert.deepEqual(missingBsdiffPackageFiles(source, platform, arch), []);
			stageBsdiffPackage(source, destination, platform, arch);
			assert.deepEqual(readdirSync(destination).sort(), expected.sort());
			for (const filename of expected) {
				assert.deepEqual(readFileSync(join(destination, filename)), readFileSync(join(source, filename)));
			}
		});
	}
}
