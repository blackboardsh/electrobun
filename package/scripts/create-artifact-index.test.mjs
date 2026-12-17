import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
	mkdtempSync,
	mkdirSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { createArtifactIndex } from "./create-artifact-index.mjs";
import { systemTarBinary } from "./windows-tar.mjs";

const version = "2.0.0-beta.7";

function manifest(target, overrides = {}) {
	return {
		schemaVersion: 1,
		product: { name: "electrobun", version },
		target,
		abi: {
			core: { name: "electrobun-core", version: 1 },
			sdk: { name: "electrobun-sdk", version: 1 },
		},
		...overrides,
	};
}

function writeCore(root, releaseName, target, overrides) {
	const staging = join(root, `staging-${releaseName}`);
	rmSync(staging, { recursive: true, force: true });
	mkdirSync(staging);
	writeFileSync(
		join(staging, "native-devkit.json"),
		JSON.stringify(manifest(target, overrides)),
	);
	const archive = join(root, `electrobun-core-${releaseName}.tar.gz`);
	execFileSync(systemTarBinary(), ["-czf", archive, "-C", staging, "native-devkit.json"]);
	return archive;
}

function fixture() {
	const root = mkdtempSync(join(tmpdir(), "electrobun-artifact-index-"));
	writeCore(root, "darwin-arm64", { os: "macos", arch: "arm64" });
	writeCore(root, "linux-x64", { os: "linux", arch: "x64" });
	writeFileSync(join(root, "electrobun-cef-darwin-arm64.tar.gz"), "CEF");
	return root;
}

function create(root) {
	return createArtifactIndex({
		artifactRoot: root,
		repository: "blackboardsh/electrobun",
		tag: `v${version}`,
		version,
		expectedPlatforms: ["macos-arm64", "linux-x64"],
	});
}

function createWithVersion(root, candidate) {
	return createArtifactIndex({
		artifactRoot: root,
		repository: "blackboardsh/electrobun",
		tag: `v${candidate}`,
		version: candidate,
		expectedPlatforms: ["macos-arm64", "linux-x64"],
	});
}

test("indexes exact-version core and optional CEF assets by devkit target", () => {
	const root = fixture();
	try {
		const name = "electrobun-spark-browser.tar.gz";
		writeFileSync(join(root, name), "portable");
		const index = create(root);
		assert.deepEqual(index.sparkBrowser, {
			url: `https://github.com/blackboardsh/electrobun/releases/download/v${version}/${name}`,
			size: 8,
			sha256: createHash("sha256").update("portable").digest("hex"),
		});
		assert.equal(index.schemaVersion, 1);
		assert.deepEqual(index.product, { name: "electrobun", version });
		assert.deepEqual(index.devkit, {
			manifest: "native-devkit.json",
			schemaVersion: 1,
		});
		assert.deepEqual(index.abi.core, { name: "electrobun-core", version: 1 });
		assert.equal(index.platforms["linux-x64"].cef, undefined);
		const cef = readFileSync(join(root, "electrobun-cef-darwin-arm64.tar.gz"));
		assert.deepEqual(index.platforms["macos-arm64"].cef, {
			url: `https://github.com/blackboardsh/electrobun/releases/download/v${version}/electrobun-cef-darwin-arm64.tar.gz`,
			size: cef.length,
			sha256: createHash("sha256").update(cef).digest("hex"),
		});
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("indexes the Windows ARM64 devkit and rejects x64 contents under its name", () => {
	const root = mkdtempSync(join(tmpdir(), "electrobun-arm64-index-"));
	const options = { artifactRoot: root, repository: "blackboardsh/electrobun", tag: `v${version}`, version, expectedPlatforms: ["windows-arm64"] };
	try {
		writeCore(root, "win-arm64", { os: "win", arch: "arm64" });
		assert.deepEqual(createArtifactIndex(options).platforms["windows-arm64"].target, { os: "win", arch: "arm64" });
		writeCore(root, "win-arm64", { os: "win", arch: "x64" });
		assert.throws(() => createArtifactIndex(options), /does not match archive target/);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("indexes the macOS Intel devkit and rejects ARM64 contents under its name", () => {
	const root = mkdtempSync(join(tmpdir(), "electrobun-intel-index-"));
	const options = { artifactRoot: root, repository: "blackboardsh/electrobun", tag: `v${version}`, version, expectedPlatforms: ["macos-x64"] };
	try {
		writeCore(root, "darwin-x64", { os: "macos", arch: "x64" });
		writeFileSync(join(root, "electrobun-cef-darwin-x64.tar.gz"), "Intel CEF");
		const platform = createArtifactIndex(options).platforms["macos-x64"];
		assert.deepEqual(platform.target, { os: "macos", arch: "x64" });
		assert.ok(platform.cef.url.endsWith("/electrobun-cef-darwin-x64.tar.gz"));
		writeCore(root, "darwin-x64", { os: "macos", arch: "arm64" });
		assert.throws(() => createArtifactIndex(options), /does not match archive target/);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("rejects an archive whose native devkit target disagrees with its name", () => {
	const root = fixture();
	try {
		writeCore(root, "linux-arm64", { os: "linux", arch: "x64" });
		assert.throws(
			() =>
				createArtifactIndex({
					artifactRoot: root,
					repository: "blackboardsh/electrobun",
					tag: `v${version}`,
					version,
					expectedPlatforms: ["macos-arm64", "linux-x64", "linux-arm64"],
				}),
			/native-devkit\.json target.*does not match archive target/,
		);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("rejects inconsistent ABI identity across platform archives", () => {
	const root = fixture();
	try {
		writeCore(root, "linux-x64", { os: "linux", arch: "x64" }, {
			abi: {
				core: { name: "electrobun-core", version: 2 },
				sdk: { name: "electrobun-sdk", version: 1 },
			},
		});
		assert.throws(() => create(root), /identity for macos-arm64 differs|identity for linux-x64 differs/);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("rejects missing release-matrix targets and tag/version mismatches", () => {
	const root = fixture();
	try {
		assert.throws(
			() =>
				createArtifactIndex({
					artifactRoot: root,
					repository: "blackboardsh/electrobun",
					tag: `v${version}`,
					version,
					expectedPlatforms: ["macos-arm64", "linux-x64", "windows-x64"],
				}),
			/do not match expected/,
		);
		assert.throws(
			() =>
				createArtifactIndex({
					artifactRoot: root,
					repository: "blackboardsh/electrobun",
					tag: "v2.0.0",
					version,
					expectedPlatforms: ["macos-arm64", "linux-x64"],
				}),
			/release tag must be/,
		);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("rejects non-exact and malformed release versions", () => {
	const root = fixture();
	try {
		for (const candidate of [
			"02.0.0",
			"2.0.0-beta.01",
			"^2.0.0",
			"latest",
			"file:../electrobun",
			"../2.0.0",
			"2.0.0\n",
		]) {
			assert.throws(
				() => createWithVersion(root, candidate),
				/invalid product\.version/,
				candidate,
			);
		}
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});

test("rejects malformed versions embedded in native devkit manifests", () => {
	const root = fixture();
	try {
		for (const embeddedVersion of ["2.0.0-beta.01", "02.0.0", "latest", "../2.0.0"]) {
			writeCore(root, "linux-x64", { os: "linux", arch: "x64" }, {
				product: { name: "electrobun", version: embeddedVersion },
			});
			assert.throws(
				() => create(root),
				/invalid product\.version/,
				embeddedVersion,
			);
		}
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});
