import assert from "node:assert/strict";
import test from "node:test";
import { installWindowsDeps } from "./windows-dependencies.mjs";

function commands(...missing) {
	const calls = [];
	installWindowsDeps(missing, (name, args) => calls.push([name, ...args]));
	return calls;
}

test("missing CMake alone never launches Visual Studio or elevation", () => {
	assert.deepEqual(commands("cmake"), [[
		"winget", "install", "--id", "Kitware.CMake", "-e",
		"--accept-package-agreements", "--accept-source-agreements",
	]]);
	assert.throws(() => installWindowsDeps(["cmake"], name => {
		assert.equal(name, "winget");
		throw new Error("winget unavailable");
	}), /winget unavailable/);
});

test("Visual Studio and CMake are requested independently", () => {
	const vs = commands("visual-studio");
	assert.equal(vs.length, 1);
	assert.equal(vs[0][0], "powershell");
	assert.equal(vs[0].at(-1), "-VisualStudioOnly");
	assert.deepEqual(commands("cmake", "visual-studio"), [...vs, ...commands("cmake")]);
	assert.deepEqual(commands(), []);
});
