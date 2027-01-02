import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { matchesGlob } from "node:path/posix";
import test from "node:test";
import { runInNewContext } from "node:vm";

const workflow = readFileSync(
	new URL("../../.github/workflows/release.yml", import.meta.url),
	"utf8",
).replace(/\r\n/g, "\n");

function job(source, name) {
	const marker = `  ${name}:\n`;
	const start = source.indexOf(marker);
	assert.notEqual(start, -1, `missing ${name} job`);
	const remaining = source.slice(start + marker.length);
	const next = remaining.search(/^  [a-zA-Z0-9_-]+:\s*$/m);
	return next === -1 ? remaining : remaining.slice(0, next);
}

function namedStep(source, name) {
	const marker = `      - name: ${name}\n`;
	const start = source.indexOf(marker);
	assert.notEqual(start, -1, `missing ${name} step`);
	const remaining = source.slice(start + marker.length);
	const next = remaining.search(/^      - /m);
	return next === -1 ? remaining : remaining.slice(0, next);
}

function stepsUsingPattern(source, actionPattern) {
	const uses = [...source.matchAll(/^      - uses: ([^\n]+)$/gm)].filter(
		([, action]) => actionPattern.test(action),
	);
	return uses.map((match) => {
		const marker = `${match[0]}\n`;
		const start = match.index;
		const remaining = source.slice(start + marker.length);
		const next = remaining.search(/^      - /m);
		return (
			next === -1
				? source.slice(start)
				: source.slice(start, start + marker.length + next)
		);
	});
}

function validatePublicationContract(source) {
	const header = source.slice(0, source.indexOf("jobs:\n"));
	assert.match(
		header,
		/permissions:\n  contents: read\n\n$/,
		"workflow permissions must default to read-only contents",
	);
	const checkoutSteps = stepsUsingPattern(source, /^actions\/checkout@/);
	assert.equal(checkoutSteps.length, 8, "audit every release checkout including the legacy desktop helper");
	for (const checkout of checkoutSteps) {
		assert.match(checkout, /^      - uses: actions\/checkout@\S+$/m);
		assert.match(
			checkout,
			/^          persist-credentials: false$/m,
			"checkout credentials must not persist into later release steps",
		);
		assert.equal(
			(checkout.match(/persist-credentials:/g) ?? []).length,
			1,
			"each checkout must declare its credential policy exactly once",
		);
	}

	assert.match(
		source,
		/^concurrency:\n  group: electrobun-release\n  cancel-in-progress: false\n  queue: max$/m,
		"all tags must share one non-cancelling publication lane",
	);
	assert.doesNotMatch(source, /group: electrobun-release-\$\{\{/);

	const build = job(source, "build");
	const release = job(source, "release");
	const npmPublish = job(source, "npm-publish");
	const npmAcceptance = job(source, "npm-acceptance");
	const mutablePublication = job(source, "publish-templates");
	const templateAcceptance = job(source, "template-acceptance");
	assert.match(build, /- os: macos-15-intel\n            platform: darwin\n            arch: x64\n            platform_name: darwin\n            artifact_platform: macos/);
	assert.match(build, /name: Verify native macOS runner architecture/);
	assert.match(release, /--expect macos-arm64,macos-x64,linux-arm64,linux-x64,windows-x64,windows-arm64/);
	assert.match(templateAcceptance, /^    needs: \[publish-templates\]$/m);
	assert.match(templateAcceptance, /^    timeout-minutes: 25$/m);
	assert.match(
		templateAcceptance,
		/- os: macos-15-intel\n            platform: macos-x64/,
		"published app launches need the Intel runner with a working desktop session",
	);
	for (const platform of ["macos-arm64", "macos-x64", "linux-x64", "linux-arm64", "windows-x64", "windows-arm64"]) {
		assert.ok(templateAcceptance.includes(`platform: ${platform}`));
	}
	assert.match(templateAcceptance, /xvfb-run -a node scripts\/accept-published-template\.mjs/);
	assert.match(templateAcceptance, /--version "\$\{\{ steps\.release-type\.outputs\.version \}\}"/);
	for (const name of ["Accept published templates on Linux", "Accept published templates on desktop"]) {
		assert.ok(
			namedStep(templateAcceptance, name).includes(
				`--hutch-source "\${{ steps.release-type.outputs.prerelease == 'false' && 'production-installer' || 'npm' }}"`,
			),
			"stable templates must be accepted with the default production installer on every platform",
		);
	}
	assert.match(templateAcceptance, /name: Retain template acceptance reports\n        if: always\(\)/);
	const reconcile = namedStep(
		release,
		"Reuse or prepare a draft Electrobun release",
	);
	const npmPreflight = namedStep(
		release,
		"Preflight npm channel monotonicity",
	);
	const releaseNodeSetup = namedStep(
		release,
		"Set up Node for npm integrity",
	);
	const createDraft = namedStep(release, "Create or refresh draft Release");
	const verifyDraft = namedStep(release, "Verify staged draft release");
	const finalizeDraft = namedStep(release, "Finalize verified draft release");
	const publicGate = namedStep(release, "Require a complete public release");
	const npmGate = namedStep(npmPublish, "Check existing npm bootstrap");
	const npmPublication = namedStep(npmPublish, "Publish npm bootstrap");
	const npmVerification = namedStep(
		npmPublish,
		"Verify published npm bootstrap",
	);
	const publicAcceptance = namedStep(
		npmAcceptance,
		"Accept public single-package npm bootstrap on ${{ matrix.platform }}",
	);
	const kitchenDownload = namedStep(
		mutablePublication,
		"Download Kitchen artifacts",
	);
	const kitchenPublication = namedStep(
		mutablePublication,
		"Publish Kitchen artifacts to R2",
	);
	const kitchenCleanup = namedStep(mutablePublication, "Remove superseded Kitchen v2 manifests");
	const kitchenCleanupValidation = namedStep(mutablePublication, "Validate Kitchen legacy manifest cleanup");
	const mutableNpmGate = namedStep(
		mutablePublication,
		"Recheck npm channel before mutable publication",
	);
	const templateValidation = namedStep(
		mutablePublication,
		"Validate template publisher",
	);
	const templatePublication = namedStep(
		mutablePublication,
		"Publish latest template channel to R2",
	);
	const kitchenBuild = namedStep(build, "Build Kitchen");
	const appleCertificate = namedStep(build, "Install Apple Certificate");
	const windowsSigningIdentity = namedStep(build, "Authenticate Windows signing identity");

	assert.equal(
		(source.match(/^    permissions:$/gm) ?? []).length,
		4,
		"only explicitly audited jobs may override workflow permissions",
	);
	assert.match(
		build,
		/^    permissions:\n      contents: read\n      id-token: write\n    strategy:$/m,
		"Windows signing may request OIDC without granting build jobs repository writes",
	);
	assert.equal(
		(source.match(/^      id-token:/gm) ?? []).length,
		1,
		"only the audited signing build may request an OIDC token",
	);
	assert.match(build, /^    environment: release$/m,
		"release signing must use an environment subject shared by all version tags");
	assert.match(windowsSigningIdentity, /^        if: matrix\.platform == 'win32'$/m);
	assert.match(windowsSigningIdentity, /^        uses: azure\/login@v2$/m);
	assert.match(kitchenBuild, /ELECTROBUN_WINDOWS_CODESIGN: \$\{\{ matrix\.platform == 'win32' && '1' \|\| '' \}\}/,
		"every Windows release must opt into signing, independently of repository rollout variables");
	const packagedWindowsInstaller = namedStep(build, "Verify packaged Windows Kitchen installer");
	assert.match(packagedWindowsInstaller, /^        if: matrix\.platform == 'win32'$/m);
	assert.match(packagedWindowsInstaller, /Expand-Archive[\s\S]*verify-windows-code-signing\.mjs/);
	assert.ok(build.indexOf("- name: Verify packaged Windows Kitchen installer") < build.indexOf("- name: Stage Kitchen artifacts"),
		"verify the actual installer ZIP before uploading release artifacts");
	assert.match(
		release,
		/^    permissions:\n      contents: write\n\n    steps:$/m,
	);
	assert.match(
		npmPublish,
		/^    permissions:\n      contents: read\n\n    steps:$/m,
	);
	assert.match(
		npmAcceptance,
		/^    permissions:\n      contents: read\n    strategy:$/m,
	);
	assert.doesNotMatch(mutablePublication, /^    permissions:$/m);
	assert.doesNotMatch(source, /secrets\s*\[|toJSON\(secrets\)/);
	assert.match(appleCertificate, /^        if: matrix\.platform == 'darwin'$/m);
	for (const secret of ["MACOS_CERTIFICATE", "MACOS_CERTIFICATE_PWD"]) {
		assert.match(
			appleCertificate,
			new RegExp(
				`^          ${secret}: \\$\\{\\{ secrets\\.${secret} \\}\\}$`,
				"m",
			),
		);
		assert.equal(
			(source.match(new RegExp(`secrets\\.${secret}\\b`, "g")) ?? []).length,
			1,
		);
	}
	for (const secret of [
		"ELECTROBUN_DEVELOPER_ID",
		"ELECTROBUN_APPLEID",
		"ELECTROBUN_APPLEIDPASS",
		"ELECTROBUN_TEAMID",
	]) {
		assert.match(
			kitchenBuild,
			new RegExp(
				`^          ${secret}: \\$\\{\\{ matrix\\.platform == 'darwin' && secrets\\.${secret} \\|\\| '' \\}\\}$`,
				"m",
			),
			`${secret} must reach only the macOS Kitchen build`,
		);
		assert.equal(
			(source.match(new RegExp(`secrets\\.${secret}\\b`, "g")) ?? []).length,
			1,
			`${secret} must not be exposed by another step`,
		);
	}
	assert.equal(
		(kitchenBuild.match(/secrets\./g) ?? []).length,
		4,
		"Kitchen may receive only its four Darwin-guarded signing secrets",
	);

	assert.match(
		reconcile,
		/--json tagName,databaseId,isDraft,isPrerelease,assets/,
	);
	assert.match(reconcile, /"\$is_draft" == "false"/);
	assert.match(
		reconcile,
		/"\$is_prerelease" != "\$EXPECTED_PRERELEASE"/,
	);
	assert.match(
		reconcile,
		/node package\/scripts\/verify-release-assets\.mjs[\s\S]*?--actual "\$existing_assets"/,
		"a public release cannot be reused before its downloaded assets verify",
	);
	assert.match(reconcile, /gh release edit "\$RELEASE_TAG"[\s\S]*?--draft=true/);
	assert.match(
		reconcile,
		/repos\/\$GITHUB_REPOSITORY\/releases\/\$release_id\/assets/,
		"draft retries must remove stale and unexpected assets before re-upload",
	);
	assert.match(reconcile, /echo "upload=true" >> "\$GITHUB_OUTPUT"/);
	assert.match(reconcile, /echo "upload=false" >> "\$GITHUB_OUTPUT"/);
	assert.match(
		npmPreflight,
		/^          RELEASE_PACKAGE_JSON: npm\/electrobun\/package\.json$/m,
	);
	assert.match(npmPreflight, /node package\/scripts\/verify-release-version\.mjs/);
	assert.match(npmPreflight, /node npm\/scripts\/check-published-bootstrap\.mjs/);
	assert.match(npmPreflight, /--tag "\$NPM_DIST_TAG"/);
	assert.match(releaseNodeSetup, /^        uses: actions\/setup-node@v6$/m);
	assert.match(releaseNodeSetup, /^          node-version: '24\.22\.1'$/m);
	assert.ok(
		release.indexOf("- name: Set up Node for npm integrity") <
			release.indexOf("- name: Preflight npm channel monotonicity"),
		"npm pack integrity must use the same pinned Node runtime as publication",
	);
	assert.ok(
		release.indexOf("- name: Preflight npm channel monotonicity") <
			release.indexOf("- name: Reuse or prepare a draft Electrobun release"),
		"the npm rollback gate must precede every GitHub release mutation",
	);
	assert.match(
		reconcile,
		/Public release \$RELEASE_TAG is incomplete or inconsistent; refusing to mutate it/,
	);
	assert.match(
		reconcile,
		/if \[\[ "\$is_draft" != "true" \]\]; then/,
		"only an existing draft may enter the clear-and-refresh path",
	);
	assert.ok(
		reconcile.indexOf('if [[ "$is_draft" != "true" ]]') <
			reconcile.indexOf('gh release edit "$RELEASE_TAG"'),
		"a public release must fail before any edit",
	);

	assert.match(
		createDraft,
		/^        if: steps\.release-state\.outputs\.upload == 'true'$/m,
	);
	assert.match(createDraft, /^        uses: softprops\/action-gh-release@v2$/m);
	assert.match(createDraft, /^          draft: true$/m);
	assert.match(
		createDraft,
		/^          prerelease: \$\{\{ steps\.release-type\.outputs\.prerelease == 'true' \}\}$/m,
	);
	assert.match(createDraft, /^          fail_on_unmatched_files: true$/m);
	assert.match(createDraft, /^          overwrite_files: true$/m);

	assert.match(
		verifyDraft,
		/\.isDraft == true and \.isPrerelease == \$prerelease/,
	);
	assert.match(verifyDraft, /gh release download "\$RELEASE_TAG"/);
	assert.match(
		verifyDraft,
		/node package\/scripts\/verify-release-assets\.mjs[\s\S]*?--actual "\$staged_assets"/,
	);
	assert.match(finalizeDraft, /gh release edit "\$RELEASE_TAG"/);
	assert.match(finalizeDraft, /--draft=false/);
	assert.match(finalizeDraft, /--prerelease="\$EXPECTED_PRERELEASE"/);
	assert.match(
		publicGate,
		/\.isDraft == false and \.isPrerelease == \$prerelease/,
	);
	assert.ok(
		release.indexOf("- name: Verify staged draft release") <
			release.indexOf("- name: Finalize verified draft release"),
		"asset verification must precede finalization",
	);
	assert.ok(
		release.indexOf("- name: Finalize verified draft release") <
			release.indexOf("- name: Require a complete public release"),
		"the release job must prove the final public state",
	);
	assert.doesNotMatch(
		release,
		/R2_|upload-kitchen-artifacts|kitchen-artifacts/,
		"the release job must not mutate Kitchen channels before the npm gate",
	);

	assert.match(npmPublish, /^    needs: \[release\]$/m);
	assert.match(npmGate, /check-published-bootstrap\.mjs/);
	assert.match(
		npmGate,
		/--tag "\$\{\{ steps\.release-type\.outputs\.dist-tag \}\}"/,
	);
	assert.ok(
		npmPublish.indexOf("- name: Check existing npm bootstrap") <
			npmPublish.indexOf("- name: Publish npm bootstrap"),
		"the monotonic npm gate must precede npm publication",
	);
	assert.match(
		npmPublication,
		/^        if: steps\.npm-state\.outputs\.exists != 'true'$/m,
	);
	assert.match(npmVerification, /check-published-bootstrap\.mjs/);
	assert.match(npmVerification, /grep -Fxq 'exists=true'/);
	assert.match(npmVerification, /^        timeout-minutes: 10$/m);
	assert.match(npmVerification, /^          max_attempts=49$/m);
	assert.match(
		npmVerification,
		/for \(\(attempt = 1; attempt <= max_attempts; attempt \+= 1\)\); do/,
		"post-publish verification must retry the entire exact registry check",
	);
	assert.match(
		npmVerification,
		/: > "\$published_state"[\s\S]*?if node npm\/scripts\/check-published-bootstrap\.mjs[\s\S]*?grep -Fxq 'exists=true'/,
		"every retry must discard stale output and rerun both integrity and dist-tag checks",
	);
	assert.match(
		npmVerification,
		/--manifest npm\/electrobun\/package\.json[\s\S]*?--tag "\$\{\{ steps\.release-type\.outputs\.dist-tag \}\}"[\s\S]*?--output "\$published_state"/,
		"every retry must validate the release manifest, exact channel, and fresh state file",
	);
	assert.match(
		npmVerification,
		/if \(\( attempt == max_attempts \)\); then[\s\S]*?exit 1/,
		"registry propagation retries must fail closed at a finite limit",
	);
	assert.match(npmVerification, /^            sleep 10$/m);
	assert.doesNotMatch(npmVerification, /while true/);
	assert.ok(
		npmPublish.indexOf("- name: Publish npm bootstrap") <
			npmPublish.indexOf("- name: Verify published npm bootstrap"),
		"the registry identity and dist-tag must be re-read after publication",
	);
	assert.doesNotMatch(npmPublish, /R2_|upload-kitchen-artifacts/);

	assert.match(npmAcceptance, /^    needs: \[npm-publish\]$/m);
	assert.match(npmAcceptance, /^    permissions:\n      contents: read$/m);
	assert.match(npmAcceptance, /^      fail-fast: false$/m);
	for (const [runner, platform] of [
		["macos-26", "macos-arm64"],
		["macos-26-intel", "macos-x64"],
		["ubuntu-24.04", "linux-x64"],
		["ubuntu-24.04-arm", "linux-arm64"],
		["windows-2022", "windows-x64"],
		["windows-11-arm", "windows-arm64"],
	]) {
		assert.match(
			npmAcceptance,
			new RegExp(`- os: ${runner}\\n            platform: ${platform}`),
		);
	}
	assert.match(
		npmAcceptance,
		/^      - name: Verify exact published npm acceptance version\n        id: release-type$/m,
	);
	assert.match(publicAcceptance, /accept-published-bootstrap\.mjs/);
	assert.match(
		publicAcceptance,
		/--version "\$\{\{ steps\.release-type\.outputs\.version \}\}"/,
	);
	assert.match(
		publicAcceptance,
		/--release-tag "\$\{\{ github\.event\.inputs\.tag \|\| github\.ref_name \}\}"/,
	);
	assert.match(
		publicAcceptance,
		/--dist-tag "\$\{\{ steps\.release-type\.outputs\.dist-tag \}\}"/,
	);
	assert.match(
		publicAcceptance,
		/--repository "\$\{\{ github\.repository \}\}"/,
	);
	assert.match(
		publicAcceptance,
		/--platform "\$\{\{ matrix\.platform \}\}"/,
	);
	assert.doesNotMatch(npmAcceptance, /updater|update-flow|test-updater/i);
	assert.doesNotMatch(npmAcceptance, /R2_|upload-kitchen-artifacts|publish-templates/);

	assert.match(mutablePublication, /^    needs: \[npm-acceptance\]$/m);
	assert.match(
		mutablePublication,
		/^      - name: Verify matching npm bootstrap version\n        id: release-type$/m,
	);
	assert.match(kitchenDownload, /^        uses: actions\/download-artifact@v7$/m);
	assert.match(kitchenDownload, /^          pattern: kitchen-\*$/m);
	assert.match(mutableNpmGate, /check-published-bootstrap\.mjs/);
	assert.match(
		mutableNpmGate,
		/--tag "\$\{\{ steps\.release-type\.outputs\.dist-tag \}\}"/,
	);
	assert.match(mutableNpmGate, /grep -Fxq 'exists=true'/);
	assert.match(
		templateValidation,
		/node --test scripts\/publish-templates\.test\.mjs/,
	);
	assert.match(kitchenPublication, /upload-kitchen-artifacts\.ts kitchen-artifacts/);
	assert.match(kitchenCleanupValidation, /hutch test \.\.\/scripts\/cleanup-kitchen-legacy-manifests\.test\.ts/);
	assert.match(kitchenCleanup, /hutch scripts\/cleanup-kitchen-legacy-manifests\.ts/);
	assert.match(kitchenCleanup, /--channel=\$\{\{ steps\.release-type\.outputs\.env \}\}/);
	assert.match(kitchenCleanup, /--expected-version=\$\{\{ steps\.release-type\.outputs\.version \}\}/);
	assert.match(kitchenCleanup, /--apply/);
	assert.ok(
		mutablePublication.indexOf("- name: Validate Kitchen legacy manifest cleanup") <
			mutablePublication.indexOf("- name: Publish Kitchen artifacts to R2"),
		"cleanup guards must pass before publishing replacement artifacts",
	);
	assert.ok(
		mutablePublication.indexOf("- name: Publish Kitchen artifacts to R2") <
			mutablePublication.indexOf("- name: Remove superseded Kitchen v2 manifests") &&
		mutablePublication.indexOf("- name: Remove superseded Kitchen v2 manifests") <
			mutablePublication.indexOf("- name: Publish latest template channel to R2"),
		"legacy manifests may only be removed after all replacement artifacts are uploaded",
	);
	assert.ok(
		mutablePublication.indexOf(
			"- name: Recheck npm channel before mutable publication",
		) < mutablePublication.indexOf("- name: Validate template publisher"),
		"a job-only rerun must recheck the live npm channel before publisher validation",
	);
	assert.ok(
		mutablePublication.indexOf("- name: Validate template publisher") <
			mutablePublication.indexOf("- name: Publish Kitchen artifacts to R2"),
		"template publisher validation must pass before the first mutable R2 write",
	);
	assert.ok(
		mutablePublication.indexOf("- name: Publish Kitchen artifacts to R2") <
			mutablePublication.indexOf("- name: Publish latest template channel to R2"),
		"Kitchen must publish only after the npm gate and before templates",
	);
	assert.match(templatePublication, /node scripts\/publish-templates\.mjs/);
}

test("serializes releases, verifies drafts, and gates mutable channels", () => {
	validatePublicationContract(workflow);
});

test("Kitchen cleanup cannot move before uploads or select a different release channel", () => {
	const publication = job(workflow, "publish-templates");
	const cleanup = namedStep(publication, "Remove superseded Kitchen v2 manifests");
	assert.throws(() => validatePublicationContract(workflow.replace(cleanup,
		cleanup.replace("--channel=${{ steps.release-type.outputs.env }}", "--channel=canary"))), { code: "ERR_ASSERTION" });
	const cleanupBlock = `      - name: Remove superseded Kitchen v2 manifests\n${cleanup}`;
	assert.ok(workflow.includes(cleanupBlock));
	const uploadMarker = "      - name: Publish Kitchen artifacts to R2\n";
	const moved = workflow.replace(cleanupBlock, "").replace(uploadMarker, `${cleanupBlock}${uploadMarker}`);
	assert.notEqual(moved, workflow);
	assert.throws(() => validatePublicationContract(moved), { code: "ERR_ASSERTION" });
});

test("contract keeps Intel build and app acceptance on 15 while CLI acceptance stays on 26", () => {
	for (const [name, before, after] of [
		["build", "macos-15-intel", "macos-26-intel"],
		["npm-acceptance", "macos-26-intel", "macos-15-intel"],
		["template-acceptance", "macos-15-intel", "macos-26-intel"],
	]) {
		const original = job(workflow, name);
		const changed = original.replace(before, after);
		assert.notEqual(changed, original);
		assert.throws(() => validatePublicationContract(workflow.replace(original, changed)), {
			code: "ERR_ASSERTION",
		});
	}
});

test("contract rejects skipping the production Hutch installer on stable releases", () => {
	for (const name of ["Accept published templates on Linux", "Accept published templates on desktop"]) {
		const step = namedStep(workflow, name);
		assert.throws(() => validatePublicationContract(workflow.replace(
			step,
			step.replace("'production-installer'", "'npm'"),
		)), { code: "ERR_ASSERTION" });
	}
});

test("contract rejects tag-local concurrency and premature public uploads", () => {
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace(
					"group: electrobun-release",
					"group: electrobun-release-${{ github.ref_name }}",
				),
			),
		{ code: "ERR_ASSERTION" },
	);
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace("          draft: true", "          draft: false"),
			),
		{ code: "ERR_ASSERTION" },
	);
});

test("contract rejects broad credentials and cross-platform Apple secrets", () => {
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace(
					"permissions:\n  contents: read",
					"permissions:\n  contents: write",
				),
			),
		{ code: "ERR_ASSERTION" },
	);
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace("          persist-credentials: false\n", ""),
			),
		{ code: "ERR_ASSERTION" },
	);
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace(
					"${{ matrix.platform == 'darwin' && secrets.ELECTROBUN_TEAMID || '' }}",
					"${{ secrets.ELECTROBUN_TEAMID || '' }}",
				),
			),
		{ code: "ERR_ASSERTION" },
	);
});

test("contract requires Windows release signing with environment OIDC and no repository writes", () => {
	const build = job(workflow, "build");
	const identity = namedStep(build, "Authenticate Windows signing identity");
	for (const changed of [
		build.replace("      contents: read", "      contents: write"),
		build.replace("      id-token: write\n", ""),
		build.replace("      id-token: write", "      id-token: write\n      packages: write"),
		build.replace("    environment: release\n", ""),
		build.replace(identity, identity.replace("if: matrix.platform == 'win32'", "if: always()")),
		build.replace(identity, identity.replace("if: matrix.platform == 'win32'", "if: matrix.platform == 'win32' && vars.ELECTROBUN_WINDOWS_CODESIGN == '1'")),
		build.replace("matrix.platform == 'win32' && '1' || ''", "matrix.platform == 'win32' && vars.ELECTROBUN_WINDOWS_CODESIGN || ''"),
	]) {
		assert.notEqual(changed, build);
		assert.throws(() => validatePublicationContract(workflow.replace(build, changed)), {
			code: "ERR_ASSERTION",
		});
	}
});

test("contract rejects single-shot or unbounded post-publish verification", () => {
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace("          max_attempts=49", "          max_attempts=1"),
			),
		{ code: "ERR_ASSERTION" },
	);
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace(
					"          for ((attempt = 1; attempt <= max_attempts; attempt += 1)); do",
					"          while true; do",
				),
			),
		{ code: "ERR_ASSERTION" },
	);
});

test("contract rejects mutable Kitchen publication before the npm gate", () => {
	const kitchenStep = `      - name: Publish Kitchen artifacts to R2\n        run: hutch scripts/upload-kitchen-artifacts.ts kitchen-artifacts\n\n`;
	assert.throws(
		() =>
			validatePublicationContract(
				workflow.replace("  npm-publish:\n", `${kitchenStep}  npm-publish:\n`),
			),
		{ code: "ERR_ASSERTION" },
	);
});

function validateReleaseTestGates(source) {
	const release = job(source, "release");
	const managed = job(source, "managed-services");
	const windowsCore = job(source, "windows-core");
	const build = job(source, "build");
	const vm = job(source, "test-vm");
	const uiCore = job(source, "ui-core");
	const warren = job(source, "warren");
	const smoke = job(source, "desktop-smoke");
	const dependencies = (body) => {
		const match = body.match(/^    needs: \[([^\]]+)\]$/m);
		assert.ok(match, "release test gates must declare their dependencies");
		return match[1].split(",").map((item) => item.trim());
	};
	assert.ok(dependencies(release).includes("build"));
	assert.ok(dependencies(release).includes("managed-services"), "publication must wait for managed client contracts");
	assert.ok(dependencies(build).includes("managed-services"), "SDK builds must wait for the early managed gate");
	assert.ok(dependencies(build).includes("windows-core"), "Windows ARM must receive the matching Core fixtures");
	assert.match(windowsCore, /uses: \.\/\.github\/workflows\/windows-core-sync\.yml/);
	assert.doesNotMatch(windowsCore, /^    (?:if|continue-on-error):/m);
	assert.ok(dependencies(vm).includes("managed-services"), "VM tests must wait for the early managed gate");
	assert.ok(dependencies(release).includes("test-vm"), "publication must wait for VM tests");
	assert.ok(dependencies(release).includes("ui-core"), "publication must wait for UI engine tests");
	assert.ok(dependencies(release).includes("warren"), "publication must wait for Warren DOM and browser tests");
	assert.ok(dependencies(smoke).includes("npm-publish"), "desktop smoke must wait for npm");
	assert.ok(dependencies(smoke).includes("publish-templates"), "desktop smoke must wait for templates");
	assert.match(vm, /uses: \.\/\.github\/workflows\/test-vm\.yml/);
	assert.match(vm, /^      release_validation: true$/m, "release must opt into release validation");
	assert.match(vm, /^      primary_only: true$/m, "release must reserve full VM suites for primary architectures");
	assert.match(uiCore, /uses: \.\/\.github\/workflows\/ui-core\.yml/);
	assert.match(warren, /uses: \.\/\.github\/workflows\/warren\.yml/);
	assert.match(smoke, /uses: \.\/\.github\/workflows\/desktop-smoke\.yml/);
	const buildRef = build.match(/^          ref: (.+)$/m)?.[1];
	assert.ok(buildRef, "release build must select an exact source ref");
	assert.equal(managed.match(/^          ref: (.+)$/m)?.[1], buildRef, "managed contracts must test the exact release ref");
	assert.match(managed, /run: hutch run test:managed-services\n/);
	assert.doesNotMatch(managed, /^\s+continue-on-error:/m, "the managed gate cannot ignore failures");
	assert.doesNotMatch(managed.split(/^    steps:/m)[0], /^\s+if:/m, "the managed gate cannot be optional");
	assert.doesNotMatch(namedStep(managed, "Test managed SDKs, native Insights, and lifecycle adapter"),
		/^\s+if:/m, "the managed test step cannot be optional");
	for (const platform of ["macos-arm64", "linux-x64", "windows-x64"]) {
		assert.ok(managed.includes(`platform: ${platform}`), `managed contracts retain ${platform} coverage`);
	}
	assert.equal(vm.match(/^      ref: (.+)$/m)?.[1], buildRef, "VM tests must build the same release ref");
	assert.equal(windowsCore.match(/^      ref: (.+)$/m)?.[1], buildRef, "Core fixtures must build the same release ref");
	assert.equal(uiCore.match(/^      ref: (.+)$/m)?.[1], buildRef, "UI engine tests must test the same release ref");
	assert.equal(warren.match(/^      ref: (.+)$/m)?.[1], buildRef, "Warren tests must test the same release ref");
	assert.match(smoke, /version: \$\{\{ github\.event\.inputs\.tag \|\| github\.ref_name \}\}/);
}

test("release test gates and post-publication desktop smoke use the release being published", () => {
	validateReleaseTestGates(workflow);
	const selectedRef = job(workflow, "managed-services").match(/^          ref: .+$/m)?.[0];
	assert.ok(selectedRef);
	assert.throws(() => validateReleaseTestGates(workflow.replace(selectedRef,
		"          ref: main")), { code: "ERR_ASSERTION" }, "managed tests cannot accidentally validate the branch instead of the requested release");
});

test("compact Spark validation runs on native release kits and the published cross-bundle matrix", () => {
	const step = namedStep(job(workflow, "build"), "Test compact Spark hosts in both optimization modes");
	assert.match(step, /ZIG: .*package\/vendors\/zig\/zig.*Windows.*\.exe/);
	assert.match(step, /dbus-run-session -- xvfb-run -a .*node package\/scripts\/test-spark-compact\.mjs package\/dist/);
	assert.doesNotMatch(step, /continue-on-error: true|^        if: .*runner\.os/m);
	const acceptance = job(workflow, "spark-cross-bundle");
	assert.match(acceptance, /needs: \[release\]/);
	assert.match(acceptance, /uses: \.\/\.github\/workflows\/spark-cross-bundle\.yml/);
	assert.match(acceptance, /tag: \$\{\{ github\.event\.inputs\.tag \|\| github\.ref_name \}\}/);
});

test("Spark relaunch runs both optimization modes with the vendored compiler on every release host", () => {
	const build = job(workflow, "build");
	const zig = "${{ github.workspace }}/package/vendors/zig/zig";
	for (const [target, suffix] of [
		["", "${{ runner.os == 'Windows' && '.exe' || '' }}"],
		["Linux ", ""],
	]) {
		const step = namedStep(build, `Test Spark Kitchen with the ${target}release devkit`);
		assert.equal(step.match(/^          ZIG: (.+)$/m)?.[1], zig + suffix);
		assert.match(step, /test-spark-kitchen\.mjs .*--release-fast\b.*--relaunch-check\b/);
	}
});

test("release tests have one automatic entry point and local updater checks retain host contracts", () => {
	const header = workflow.slice(0, workflow.indexOf("jobs:\n"));
	assert.match(header, /on:\n  push:\n    tags:\n      - 'v\*'/);
	assert.doesNotMatch(header, /^  pull_request:|^    branches:/m);
	assert.equal(existsSync(new URL("../../.github/workflows/managed-services-checks.yml", import.meta.url)), false);
	for (const name of ["warren", "ui-core", "test-vm"]) {
		const helper = readFileSync(new URL(`../../.github/workflows/${name}.yml`, import.meta.url), "utf8");
		const events = helper.slice(helper.indexOf("on:\n"), helper.indexOf("permissions:\n"));
		assert.match(events, /^  workflow_call:/m, `${name} must remain reusable by release`);
		assert.match(events, /^  workflow_dispatch:/m, `${name} keeps explicit manual diagnostics`);
		assert.doesNotMatch(events, /^  (?:push|pull_request):/m, `${name} cannot launch a separate automatic test workflow`);
	}
	const config = readFileSync(new URL("../hutch.config.ts", import.meta.url), "utf8");
	const updater = config.match(/"test:updater-unit":\s*"([^"]+)"/)?.[1];
	assert.ok(updater, "local release checks must retain the updater task");
	assert.match(updater, /node --test [^&]*scripts\/updater-lifecycle-host\.test\.mjs/);
});

test("both mobile probes follow the browser kit and keep platform smoke scripts separate", () => {
	for (const platform of ["android", "ios"]) {
		const filename = `.github/workflows/mobile-${platform}-probe.yml`;
		const workflow = readFileSync(new URL("../../" + filename, import.meta.url), "utf8").replace(/\r\n/g, "\n");
		const paths = workflow.match(/^on:\n  push:\n    branches: \[prototype\/mobile-combined\]\n    paths:\n((?:      .+\n)+)/m);
		assert.ok(paths, `${platform} probe must stay on the mobile branch`);
		const patterns = [...paths[1].matchAll(/^      - '([^']+)'$/gm)].map(match => match[1]);
		const triggers = file => patterns.some(pattern => matchesGlob(file, pattern));
		for (const file of [
			filename, "package/src/mobile/stage.mjs", "package/src/mobile/native/mobile.h",
			"package/src/ui-core/src/render/ui.wgsl", "package/src/ui-core/src/browser.zig",
			"package/src/ui-core/build-browser.sh", "package/src/ui-core/testdata/fonts/Roboto-Subset.ttf",
			"package/src/browser/hop/compiler.js", "package/src/browser/hop/package-lock.json",
			"package/src/browser/gpu-ui/surface.js", "package/src/sdks/hop/index.ts",
			"package/scripts/stage-spark-sdk.mjs", "package/package.json", "templates/hop-catalog.mjs",
			"templates/spark-bunny/view.html", "templates/spark-mobile-notes/icon.png",
			"templates/mobile-zig/electrobun.config.ts", "templates/mobile-rust/electrobun.config.ts",
		]) assert.ok(triggers(file), `${platform} probe misses ${file}`);
		assert.equal(triggers("package/src/mobile/android/smoke.sh"), platform === "android");
		assert.equal(triggers("package/src/mobile/ios/smoke.mjs"), platform === "ios");
		assert.ok(!triggers("package/src/native/win/nativeWrapper.cpp"));
		assert.ok(!triggers("templates/spark-bunny/README.md"));
	}
});

test("the reusable Warren gate runs DOM and browser regressions on the requested release ref", () => {
	const warren = readFileSync(new URL("../../.github/workflows/warren.yml", import.meta.url), "utf8");
	assert.match(warren, /workflow_call:\n    inputs:\n      ref:/);
	assert.match(warren, /ref: \$\{\{ inputs\.ref \|\| github\.sha \}\}/);
	assert.match(warren, /run: hutch run test:warren\n/);
	assert.match(warren, /run: hutch run test:warren:browser\n/);
	assert.match(warren, /playwright@\d+\.\d+\.\d+/);
});

test("test gate contract rejects early publication or premature desktop smoke", () => {
	for (const [before, after] of [
		["needs: [managed-services, build, test-vm, ui-core, warren]", "needs: [build, test-vm, ui-core, warren]"],
		["needs: [managed-services, build, test-vm, ui-core, warren]", "needs: [managed-services, build, ui-core, warren]"],
		["needs: [managed-services, build, test-vm, ui-core, warren]", "needs: [managed-services, build, test-vm, warren]"],
		["needs: [managed-services, build, test-vm, ui-core, warren]", "needs: [managed-services, build, test-vm, ui-core]"],
		["  build:\n    needs: [managed-services, windows-core]", "  build:\n    needs: [windows-core]"],
		["  build:\n    needs: [managed-services, windows-core]", "  build:\n    needs: [managed-services]"],
		["  windows-core:\n", "  windows-core:\n    if: false\n"],
		["  test-vm:\n    needs: [managed-services]", "  test-vm:"],
		["run: hutch run test:managed-services", "run: hutch --version"],
		["  managed-services:\n", "  managed-services:\n    continue-on-error: true\n"],
		["  managed-services:\n", "  managed-services:\n    if: false\n"],
		["      - name: Test managed SDKs, native Insights, and lifecycle adapter\n", "      - name: Test managed SDKs, native Insights, and lifecycle adapter\n        if: false\n"],
		["      release_validation: true", "      release_validation: false"],
		["      primary_only: true", "      primary_only: false"],
		["needs: [npm-publish, publish-templates]", "needs: [npm-publish]"],
		["needs: [npm-publish, publish-templates]", "needs: [publish-templates]"],
	]) {
		assert.throws(() => validateReleaseTestGates(workflow.replace(before, after)), { code: "ERR_ASSERTION" });
	}
});

function validateIntelGuiMatrices(source, intelSelector, armSelector, armTarget = { runner: "macos-15", platform: "macos-arm64", python: "arm64" }) {
	const expression = source.match(/^        include: \$\{\{ fromJSON\((.+)\) \}\}$/m)?.[1];
	assert.ok(expression, "GUI workflow must expose its selectable runner matrices");
	const alternatives = [...expression.matchAll(/'(\[[^']+\])'/g)];
	assert.ok(alternatives.length > 1, "validate both targeted and full GUI matrices");
	assert.equal(expression.slice(0, alternatives[0].index).trim(), `${intelSelector} &&`);
	const matrices = alternatives.map(([, json]) => JSON.parse(json));
	assert.equal(matrices[0].length, 1, "the Intel-only selector must schedule one runner");
	assert.equal(matrices[0][0].runner, "macos-15-intel");
	assert.ok(matrices.at(-1).length > 1, "the default must retain the full platform matrix");
	for (const [index, matrix] of matrices.entries()) {
		if (armSelector) {
			for (const arm of matrix.filter(({ runner, platform, arch }) => runner.startsWith("macos-") && (platform === "macos-arm64" || arch === "arm64"))) {
				assert.deepEqual(arm, armTarget,
					"focused and full ARM routes must use the same native runner");
			}
		}
		if (armSelector && index === 1) {
			assert.equal(expression.slice(alternatives[0].index + alternatives[0][0].length, alternatives[1].index).trim(), `|| ${armSelector} &&`);
			assert.deepEqual(matrix, [armTarget],
				"only the explicit ARM-only selection may omit Intel macOS coverage");
			continue;
		}
		const selector = index > 0
			? expression.slice(alternatives[index - 1].index + alternatives[index - 1][0].length, alternatives[index].index).trim()
			: "";
		if (selector === "|| inputs.primary_only &&") {
			assert.deepEqual(matrix, [armTarget,
				{ runner: "ubuntu-24.04", arch: "x64" },
				{ runner: "windows-2022", arch: "x64" },
			], "the primary release matrix delegates secondary checks to their release builds");
			continue;
		}
		const macOS = matrix.filter(({ runner }) => runner.startsWith("macos-"));
		if (macOS.length === 0) continue;
		const intel = macOS.filter(({ runner, platform, arch }) =>
			runner.endsWith("-intel") || platform === "macos-x64" || arch === "x64");
		assert.equal(intel.length, 1, "every macOS GUI group must retain native Intel coverage");
		assert.equal(intel[0].runner, "macos-15-intel", "all Intel GUI routes need a desktop session");
		if ("platform" in intel[0]) {
			assert.equal(intel[0].platform, "macos-x64");
			assert.equal(intel[0].python, "x64");
		} else {
			assert.equal(intel[0].arch, "x64");
		}
	}
}

for (const [filename, intelSelector, armSelector, armTarget] of [
	["test-vm.yml", "(inputs.macos_intel_only || inputs.macos_intel_graphics_only)", "inputs.macos_arm_only", { runner: "macos-26", arch: "arm64" }],
	["source-desktop-smoke.yml", "inputs.runners == 'macos-intel'"],
	["desktop-smoke.yml", "inputs.macos_intel_only", "inputs.macos_arm_only", { runner: "macos-26", platform: "macos-arm64", python: "arm64" }],
]) {
	const source = readFileSync(new URL(`../../.github/workflows/${filename}`, import.meta.url), "utf8")
		.replace(/\r\n/g, "\n");
	test(`${filename} routes every Intel GUI selection to macOS 15`, () => {
		validateIntelGuiMatrices(source, intelSelector, armSelector, armTarget);
	});
	test(`${filename} rejects a single Intel GUI branch reverting to macOS 26`, () => {
		const runner = '"runner":"macos-15-intel"';
		const occurrences = [...source.matchAll(new RegExp(runner, "g"))];
		assert.ok(occurrences.length >= 2, "check both targeted and default Intel routes");
		for (const { index } of occurrences) {
			const changed = source.slice(0, index) + source.slice(index).replace(runner, '"runner":"macos-26-intel"');
			assert.throws(() => validateIntelGuiMatrices(changed, intelSelector, armSelector, armTarget), { code: "ERR_ASSERTION" });
		}
	});
}

const publishedSmokeWorkflow = readFileSync(new URL("../../.github/workflows/desktop-smoke.yml", import.meta.url), "utf8");
const windowDiagnosticWorkflow = readFileSync(new URL("../../.github/workflows/test-vm.yml", import.meta.url), "utf8");
test("focused macOS window diagnostics select both native architectures and preserve release defaults", () => {
	assert.match(windowDiagnosticWorkflow, /macos_window_only:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	const matrix = windowDiagnosticWorkflow.match(/inputs\.macos_window_only && '(\[[^']+\])'/)?.[1];
	assert.ok(matrix);
	assert.deepEqual(JSON.parse(matrix), [{ runner: "macos-26", arch: "arm64" }, { runner: "macos-15-intel", arch: "x64" }]);
	const focused = namedStep(windowDiagnosticWorkflow, "Run focused macOS window diagnostic");
	assert.match(focused, /if: runner\.os == 'macOS' && github\.event_name == 'workflow_dispatch' && inputs\.macos_window_only/);
	assert.match(focused, /run: hutch test:vm --macos-window-only/);
	const full = namedStep(windowDiagnosticWorkflow, "Run VM validation (macOS and Windows desktop)");
	assert.ok(full.includes("!(github.event_name == 'workflow_dispatch' && inputs.macos_window_only)"));
	assert.match(full, /run: hutch test:vm \$\{\{ inputs\.release_validation && '--release-validation' \|\| '' \}\}/);
	assert.match(windowDiagnosticWorkflow, /electrobun-window-diagnostic-\*\/\*\*/);
});
test("window diagnostic dispatch rejects conflicting runner and graphics selections", () => {
	const step = namedStep(windowDiagnosticWorkflow, "Validate focused macOS window selection");
	assert.match(step, /if: github\.event_name == 'workflow_dispatch' && inputs\.macos_window_only/);
	const script = step.match(/node -e '([^']+)'/)[1];
	assert.doesNotThrow(() => runInNewContext(script, { process: { env: {} } }));
	for (const key of ["GRAPHICS_ONLY", "INTEL_ONLY", "ARM_ONLY", "WINDOWS_ARM_ONLY", "WINDOWS_UI_ONLY", "WINDOWS_GPU_ONLY", "LINUX_UPDATER_ONLY"]) {
		assert.doesNotThrow(() => runInNewContext(script, { process: { env: { [key]: "false" } } }));
		assert.throws(() => runInNewContext(script, { process: { env: { [key]: "true" } } }), /cannot be combined/);
	}
});
test("focused Windows GPU diagnostics select native x64 and ARM while preserving full release defaults", () => {
	assert.match(windowDiagnosticWorkflow, /windows_gpu_only:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	const expression = windowDiagnosticWorkflow.match(/^        include: \$\{\{ fromJSON\((.+)\) \}\}$/m)[1];
	const selected = inputs => JSON.parse(runInNewContext(expression, { inputs }));
	assert.deepEqual(selected({ windows_hosted_only: true }), [{ runner: "windows-2022", arch: "x64" }]);
	const hosted = namedStep(windowDiagnosticWorkflow, "Exercise Windows hosted app renderers");
	assert.ok(hosted.includes("github.event_name == 'workflow_dispatch' && inputs.windows_hosted_only"));
	assert.ok(hosted.includes("hutch test:remote-web-app-template"));
	assert.ok(namedStep(windowDiagnosticWorkflow, "Run VM validation (macOS and Windows desktop)").includes("!(github.event_name == 'workflow_dispatch' && inputs.windows_hosted_only)"));
	assert.deepEqual(selected({ windows_gpu_only: true }), [
		{ runner: "windows-2022", arch: "x64" }, { runner: "windows-11-arm", arch: "arm64" },
	]);
	assert.deepEqual(selected({}), [
		{ runner: "macos-26", arch: "arm64" }, { runner: "macos-15-intel", arch: "x64" },
		{ runner: "ubuntu-24.04", arch: "x64" }, { runner: "ubuntu-24.04-arm", arch: "arm64" },
		{ runner: "windows-2022", arch: "x64" }, { runner: "windows-11-arm", arch: "arm64" },
	]);
	const focused = namedStep(windowDiagnosticWorkflow, "Run focused Windows GPU diagnostic");
	assert.match(focused, /if: runner\.os == 'Windows' && github\.event_name == 'workflow_dispatch' && inputs\.windows_gpu_only/);
	assert.match(focused, /run: hutch test:vm --windows-gpu-only/);
	const full = namedStep(windowDiagnosticWorkflow, "Run VM validation (macOS and Windows desktop)");
	assert.ok(full.includes("!(github.event_name == 'workflow_dispatch' && inputs.windows_gpu_only)"));
	assert.match(full, /run: hutch test:vm \$\{\{ inputs\.release_validation && '--release-validation' \|\| '' \}\}/);
});
test("Windows GPU dispatch rejects every conflicting runner or diagnostic selection before setup", () => {
	const step = namedStep(windowDiagnosticWorkflow, "Validate focused Windows GPU selection");
	assert.match(step, /if: github\.event_name == 'workflow_dispatch' && inputs\.windows_gpu_only/);
	const script = step.match(/node -e '([^']+)'/)[1];
	assert.doesNotThrow(() => runInNewContext(script, { process: { env: {} } }));
	for (const [key, input] of [
		["MACOS_GRAPHICS_ONLY", "macos_intel_graphics_only"], ["MACOS_INTEL_ONLY", "macos_intel_only"],
		["MACOS_ARM_ONLY", "macos_arm_only"], ["MACOS_WINDOW_ONLY", "macos_window_only"],
		["WINDOWS_ARM_ONLY", "windows_arm_only"], ["WINDOWS_UI_ONLY", "windows_native_ui_only"],
		["LINUX_UPDATER_ONLY", "linux_updater_only"],
	]) {
		assert.ok(step.includes(`${key}: \${{ inputs.${input} }}`), `${input} must reach the validator`);
		assert.doesNotThrow(() => runInNewContext(script, { process: { env: { [key]: "false" } } }));
		assert.throws(() => runInNewContext(script, { process: { env: { [key]: "true" } } }), /cannot be combined/);
	}
	assert.ok(windowDiagnosticWorkflow.indexOf(step) < windowDiagnosticWorkflow.indexOf("uses: ./.github/actions/install-hutch"));
});
test("Windows GPU jobs verify native OS and script runtime architecture before building", () => {
	const step = namedStep(windowDiagnosticWorkflow, "Verify native Windows GPU runner architecture");
	assert.match(step, /OSArchitecture\.ToString\(\)\.ToLowerInvariant\(\)/);
	assert.match(step, /if \(\$nativeArch -ne \$env:EXPECTED_ARCH\) \{ throw/);
	assert.match(step, /EXPECTED_ARCH: \$\{\{ matrix\.arch \}\}/);
	const probes = [...step.matchAll(/(?:node|hutch) -e '([^']+)'/g)].map(([, script]) => script);
	assert.equal(probes.length, 2, "verify both Node and the actual Hutch script runtime");
	assert.equal([...step.matchAll(/if \(\$LASTEXITCODE -ne 0\) \{ throw/g)].length, 2);
	for (const script of probes) for (const arch of ["x64", "arm64"]) {
		const process = { platform: "win32", arch, env: { EXPECTED_ARCH: arch } };
		assert.doesNotThrow(() => runInNewContext(script, { process }));
		assert.throws(() => runInNewContext(script, { process: { ...process, arch: arch === "x64" ? "arm64" : "x64" } }), /Expected native Windows/);
		assert.throws(() => runInNewContext(script, { process: { ...process, platform: "darwin" } }), /Expected native Windows/);
	}
	assert.ok(windowDiagnosticWorkflow.indexOf(step) < windowDiagnosticWorkflow.indexOf("Run focused Windows GPU diagnostic"));
});
test("Mac window and Windows GPU diagnostics use independent groups without changing full-suite concurrency", () => {
	const group = windowDiagnosticWorkflow.match(/^  group: (.+)$/m)[1];
	const evaluate = inputs => group.replace(/\$\{\{ (.+?) \}\}/g, (_, expression) =>
		runInNewContext(expression, { github: { ref: "refs/heads/main" }, inputs }));
	assert.equal(evaluate({}), "test-vm-refs/heads/main");
	assert.equal(evaluate({ disable_window_phase_sampling: true }), "test-vm-refs/heads/main-no-phase-sampling");
	assert.equal(evaluate({ macos_window_only: true }), "test-vm-refs/heads/main-macos-window");
	assert.equal(evaluate({ windows_gpu_only: true }), "test-vm-refs/heads/main-windows-gpu");
	assert.equal(evaluate({ macos_window_only: true, disable_window_phase_sampling: true }), "test-vm-refs/heads/main-macos-window-no-phase-sampling");
	assert.match(windowDiagnosticWorkflow, /cancel-in-progress: false/);
});
test("published desktop smoke uses native ARM macOS 26 in focused and full matrices", () => {
	assert.match(publishedSmokeWorkflow, /macos_arm_only:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	const expression = publishedSmokeWorkflow.match(/^        include: \$\{\{ fromJSON\((.+)\) \}\}$/m)[1];
	const matrices = [...expression.matchAll(/'(\[[^']+\])'/g)].map(([, json]) => JSON.parse(json));
	assert.deepEqual(matrices.at(-1), [
		{ runner: "macos-26", platform: "macos-arm64", python: "arm64" },
		{ runner: "macos-15-intel", platform: "macos-x64", python: "x64" },
		{ runner: "ubuntu-24.04", platform: "linux-x64", python: "x64" },
		{ runner: "ubuntu-24.04-arm", platform: "linux-arm64", python: "arm64" },
		{ runner: "windows-2022", platform: "windows-x64", python: "x64" },
		{ runner: "windows-11-arm", platform: "windows-arm64", python: "x64" },
	]);
	const branch = '"runner":"macos-26","platform":"macos-arm64","python":"arm64"';
	const occurrences = [...publishedSmokeWorkflow.matchAll(new RegExp(branch, "g"))];
	assert.equal(occurrences.length, 2, "check both targeted and default ARM routes");
	for (const { index } of occurrences) {
		for (const replacement of [branch.replace('macos-26', 'macos-15'), branch.replace('"python":"arm64"', '"python":"x64"')]) {
			const changed = publishedSmokeWorkflow.slice(0, index) + publishedSmokeWorkflow.slice(index).replace(branch, replacement);
			assert.throws(() => validateIntelGuiMatrices(changed, "inputs.macos_intel_only", "inputs.macos_arm_only",
				{ runner: "macos-26", platform: "macos-arm64", python: "arm64" }), { code: "ERR_ASSERTION" });
		}
	}
});

test("published desktop smoke rejects ARM selection combined with focused Bunny diagnostics", () => {
	const step = namedStep(publishedSmokeWorkflow, "Validate focused Bunny diagnostic selection");
	assert.match(step, /MACOS_ARM_ONLY: \$\{\{ inputs.macos_arm_only \}\}/);
	const script = step.match(/node -e '([^']+)'/)[1];
	for (const selection of [{ INTEL_ONLY: "true" }, { WINDOWS_X64_ONLY: "true" }]) {
		const env = { ...selection, SCENARIOS: "bunny", DIAGNOSTICS: "true" };
		assert.doesNotThrow(() => runInNewContext(script, { process: { env } }));
		assert.throws(() => runInNewContext(script, { process: { env: { ...env, MACOS_ARM_ONLY: "true" } } }), /Bunny diagnostics require one focused runner/);
	}
});

function evaluateWorkflowExpression(value, context) {
	const expression = value.match(/^\$\{\{\s*(.*?)\s*\}\}$/)?.[1];
	return expression === undefined ? value : runInNewContext(expression, {
		startsWith: (value, prefix) => value.startsWith(prefix),
		fromJSON: JSON.parse,
		format: (pattern, ...values) => pattern.replace(/\{(\d+)\}/g, (_, index) => String(values[Number(index)])),
		github: {}, inputs: {},
		...context,
	});
}

const releaseBuildTargets = [...job(workflow, "build").matchAll(
	/^          - os: ([\w.-]+)\n            platform: (\w+)\n            arch: (\w+)/gm,
)].map(([, os, platform, arch]) => ({ os, platform, arch }));
const primaryBuildTargets = new Set(["darwin-arm64", "linux-x64", "win32-x64"]);

test("release keeps six artifact builds and six published desktop acceptance targets", () => {
	assert.deepEqual(releaseBuildTargets.map(({ platform, arch }) => `${platform}-${arch}`).sort(),
		["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64", "win32-arm64", "win32-x64"]);
	const smokeMatrix = job(publishedSmokeWorkflow, "smoke").match(/^        include: (.+)$/m)?.[1];
	assert.ok(smokeMatrix);
	const targets = evaluateWorkflowExpression(smokeMatrix, { inputs: {} });
	assert.deepEqual(Array.from(targets, ({ platform }) => platform).sort(),
		["linux-arm64", "linux-x64", "macos-arm64", "macos-x64", "windows-arm64", "windows-x64"]);
});

test("only the Windows x64 release VM can overlap Core stress with one updater lifecycle", () => {
	const vm = job(windowDiagnosticWorkflow, "test");
	const condition = vm.match(/^      ELECTROBUN_WINDOWS_VM_OVERLAP: (.+)$/m)?.[1];
	const matrix = vm.match(/^        include: (.+)$/m)?.[1];
	assert.ok(condition);
	assert.ok(matrix);
	for (const inputs of [{}, { release_validation: false }, { release_validation: true }]) {
		const enabled = Array.from(evaluateWorkflowExpression(matrix, { inputs }))
			.filter(target => evaluateWorkflowExpression(condition, { inputs, matrix: target }) === "1")
			.map(({ runner, arch }) => [runner, arch]);
		assert.deepEqual(enabled, inputs.release_validation ? [["windows-2022", "x64"]] : []);
	}
});

test("only paired release VMs delegate callback fixtures to all six mandatory release builds", () => {
	assert.match(job(workflow, "test-vm"), /^      callback_tests_in_build: true$/m);
	assert.match(windowDiagnosticWorkflow,
		/callback_tests_in_build:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	const selection = job(windowDiagnosticWorkflow, "test").match(/^      ELECTROBUN_CALLBACK_TESTS_IN_BUILD: (.+)$/m)?.[1];
	assert.ok(selection);
	for (const inputs of [{}, { release_validation: true }, { callback_tests_in_build: true }]) {
		assert.equal(evaluateWorkflowExpression(selection, { inputs }), "0");
	}
	assert.equal(evaluateWorkflowExpression(selection, {
		inputs: { release_validation: true, callback_tests_in_build: true },
	}), "1");
	const build = job(workflow, "build");
	for (const name of ["Rust", "Go", "Zig"]) {
		const step = namedStep(build, `Test ${name} Kitchen callback isolation`);
		assert.match(step, /^        working-directory: kitchen$/m);
		assert.equal(step.match(/^        run: (.+)$/m)?.[1], `node scripts/test-${name.toLowerCase()}-webview-observations.mjs`);
	}
});

test("release runs three primary VM suites while standalone full matrices remain available", () => {
	assert.match(windowDiagnosticWorkflow,
		/release_validation:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	assert.match(windowDiagnosticWorkflow,
		/primary_only:\n        description: [^\n]+\n        type: boolean\n        default: false/);
	const vm = job(windowDiagnosticWorkflow, "test");
	const matrix = vm.match(/^        include: (.+)$/m)[1];
	const manual = evaluateWorkflowExpression(matrix, { inputs: {} });
	const standaloneRelease = evaluateWorkflowExpression(matrix, { inputs: { release_validation: true } });
	const release = evaluateWorkflowExpression(matrix, { inputs: { release_validation: true, primary_only: true } });
	assert.equal(manual.length, 6);
	assert.deepEqual(JSON.parse(JSON.stringify(standaloneRelease)), JSON.parse(JSON.stringify(manual)),
		"callers must explicitly opt into the primary-only matrix");
	assert.deepEqual(JSON.parse(JSON.stringify(release)), [
		{ runner: "macos-26", arch: "arm64" },
		{ runner: "ubuntu-24.04", arch: "x64" },
		{ runner: "windows-2022", arch: "x64" },
	]);
	for (const name of ["Run Linux desktop tests", "Run VM validation (macOS and Windows desktop)"]) {
		const step = namedStep(vm, name);
		const selection = step.match(/hutch test:vm (\$\{\{[^\n]+\}\})/)?.[1];
		assert.ok(selection, `${name} must pass the release validation mode to the tested planner`);
		assert.equal(evaluateWorkflowExpression(selection, { inputs: {} }), "");
		assert.equal(evaluateWorkflowExpression(selection, { inputs: { release_validation: false } }), "");
		assert.equal(evaluateWorkflowExpression(selection, { inputs: { release_validation: true } }), "--release-validation");
		assert.doesNotMatch(step, /^\s+continue-on-error:/m);
	}
	assert.match(vm, /electrobun-check-architecture-\*\/\*\*/,
		"secondary architecture failures must retain their diagnostics");
	assert.doesNotMatch(job(workflow, "build"), /run: node scripts\/(?:core-synchronization-stress|test-windows-threaded-shutdown)\.mjs/,
		"native synchronization belongs to the selected validation plan, without a duplicate build run");
});

function validateSecondaryBuildChecks(source) {
	const build = job(source, "build");
	const names = [
		"Test secondary Linux architecture against release devkit",
		"Test secondary desktop architecture against release devkit",
	];
	for (const name of names) {
		const step = namedStep(build, name);
		assert.match(step, /hutch scripts\/test-vm\.ts --architecture-only --reuse-devkit/);
		assert.match(step, /^        working-directory: package$/m);
		assert.doesNotMatch(step, /^\s+continue-on-error:/m);
		for (const prerequisite of ["Build for ${{ matrix.platform_name }}-${{ matrix.arch }}", "Install Apple Certificate", "Prepare Kitchen against local devkit"]) {
			assert.ok(build.indexOf(`name: ${name}\n`) > build.indexOf(`name: ${prerequisite}\n`), `${name} must reuse the prepared release devkit`);
		}
		assert.ok(build.indexOf(`name: ${name}\n`) < build.indexOf("name: Clean up after artifact upload\n"), `${name} needs the current build's tools`);
		assert.ok(build.indexOf(`name: ${name}\n`) < build.indexOf("name: Build Kitchen\n"), `${name} must pass before publication artifacts are staged`);
	}
	for (const matrix of releaseBuildTargets) {
		const selected = names.filter(name => {
			const condition = namedStep(build, name).match(/^        if: (.+)$/m)?.[1];
			assert.ok(condition);
			return evaluateWorkflowExpression(`\${{ ${condition} }}`, { matrix });
		});
		assert.equal(selected.length, primaryBuildTargets.has(`${matrix.platform}-${matrix.arch}`) ? 0 : 1,
			`${matrix.os} needs exactly its full VM or focused build validation`);
	}
	const linux = namedStep(build, names[0]);
	assert.match(linux, /dbus-run-session -- xvfb-run -a -s '-screen 0 1920x1080x24'/);
	assert.match(linux, /openbox > "\$RUNNER_TEMP\/architecture-openbox\.log"/);
	assert.match(linux, /LIBGL_ALWAYS_SOFTWARE: '1'/);
	assert.match(linux, /WEBKIT_DISABLE_DMABUF_RENDERER: '1'/);
	assert.match(linux, /vulkaninfo --summary/);
	assert.match(namedStep(build, "Install Linux build dependencies"), /mesa-utils mesa-vulkan-drivers vulkan-tools/);
	const desktop = namedStep(build, names[1]);
	assert.match(desktop, /shell: node \.\.\/scripts\/ci-desktop-shell\.mjs \{0\} 3600/);
	assert.match(desktop, /ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: \$\{\{ matrix\.platform == 'win32' && vars\.ELECTROBUN_WINDOWS_SIGNING_TESTS == '1' && '1' \|\| '0' \}\}/);
	assert.match(namedStep(build, "Preserve secondary Windows user temporary directory"), /ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP=\$env:TEMP/);
	const desktopSetup = namedStep(build, "Prepare secondary Windows desktop shell");
	const runBody = step => step.slice(step.indexOf("        run: |")).split(/\n      #/)[0].trimEnd();
	assert.equal(runBody(desktopSetup),
		runBody(namedStep(windowDiagnosticWorkflow, "Prepare Windows desktop shell")),
		"secondary Windows checks need the same real notification-area desktop as VM validation");
	const diagnostics = namedStep(build, "Upload secondary architecture diagnostics");
	assert.match(diagnostics, /^        if: always\(\) && /m);
	assert.match(diagnostics, /name: architecture-checks-\$\{\{ matrix\.platform_name \}\}-\$\{\{ matrix\.arch \}\}/);
	assert.match(diagnostics, /electrobun-test-vm-\*\/\*\*/);
	assert.match(diagnostics, /electrobun-native-sdk-architecture-\*\/\*\*/);
	assert.match(diagnostics, /updater-lifecycle-e2e-diagnostics-\*\/\*\*/);
	for (const matrix of releaseBuildTargets) {
		const condition = diagnostics.match(/^        if: (.+)$/m)[1];
		assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { matrix, always: () => true }),
			!primaryBuildTargets.has(`${matrix.platform}-${matrix.arch}`));
	}
}

test("secondary architecture checks reuse each release build and preserve desktop execution and diagnostics", () => {
	validateSecondaryBuildChecks(workflow);
	for (const [before, after] of [
		["--architecture-only --reuse-devkit", "--architecture-only"],
		["if: matrix.platform == 'linux' && matrix.arch == 'arm64'", "if: false"],
		["shell: node ../scripts/ci-desktop-shell.mjs {0} 3600", "shell: pwsh"],
		["name: architecture-checks-${{ matrix.platform_name }}-${{ matrix.arch }}", "name: architecture-checks"],
	]) {
		assert.throws(() => validateSecondaryBuildChecks(workflow.replace(before, after)), { code: "ERR_ASSERTION" });
	}
});

test("Windows desktop setup opts in only on the intended disposable runners in their original shell", () => {
	const sourceSmoke = readFileSync(new URL("../../.github/workflows/source-desktop-smoke.yml", import.meta.url), "utf8");
	for (const [source, release, standalone] of [
		[workflow, true, false], [windowDiagnosticWorkflow, false, false],
		[publishedSmokeWorkflow, false, false], [sourceSmoke, false, true],
	]) {
		const step = namedStep(source, release ? "Prepare secondary Windows desktop shell" : "Prepare Windows desktop shell");
		assert.equal(step.match(/^        if: (.+)$/m)[1],
			release ? "matrix.platform == 'win32' && matrix.arch == 'arm64'" : "runner.os == 'Windows'");
		assert.equal(step.match(/^        shell: (.+)$/m)[1],
			standalone ? "powershell" : "node scripts/ci-desktop-shell.mjs {0} 120");
		assert.doesNotMatch(step, /working-directory:|continue-on-error:/);
		assert.match(step, /^[ \t]+& \.\/scripts\/prepare-windows-desktop\.ps1$/m);
		assert.doesNotMatch(source, /DisablePrivacyExperience|UserOOBEBroker|Shell_TrayWnd/);
		const profile = step.match(/^          ELECTROBUN_DISPOSABLE_WINDOWS_DESKTOP: (.+)$/m)[1];
		for (const image of ["windows-11-arm", "windows-2025", "windows-2022", "unknown"]) {
			for (const environment of ["github-hosted", "self-hosted"]) {
				const expected = environment === "github-hosted" && (image === "windows-11-arm" || standalone && image === "windows-2025")
					? "github" : !release && !standalone && environment === "self-hosted" && image === "windows-2022"
						? "namespace" : "unsupported";
				const matrix = release ? { os: image } : { runner: image };
				assert.equal(evaluateWorkflowExpression(profile, { matrix, runner: { environment } }), expected);
				if (expected === "namespace") {
					const bridge = source.match(/^      ELECTROBUN_WINDOWS_DESKTOP_BRIDGE: (.+)$/m)[1];
					assert.equal(evaluateWorkflowExpression(bridge, { matrix }), "1");
				}
			}
		}
	}
	const script = readFileSync(new URL("../../scripts/prepare-windows-desktop.ps1", import.meta.url), "utf8");
	const guard = script.slice(0, script.search(/New-Item|Stop-Process|SendWait|Start-Process/));
	assert.match(guard, /\$env:GITHUB_ACTIONS -ne 'true' -or \$env:RUNNER_OS -ne 'Windows' -or/);
	assert.match(guard, /\$profileName = \$env:ELECTROBUN_DISPOSABLE_WINDOWS_DESKTOP/);
	assert.match(guard, /\$bridged = \$env:ELECTROBUN_WINDOWS_DESKTOP_BRIDGE -eq '1'/);
	assert.match(guard, /-not \(\(\$profileName -eq 'github' -and -not \$bridged\) -or\s+\(\$profileName -eq 'namespace' -and \$bridged\)\)\) \{\s+throw /);
	assert.match(script, /\$runnerSession = \(Get-Process -Id \$PID\).SessionId/);
	assert.match(script, /UserOOBEBroker,CloudExperienceHostBroker,WWAHost .*Where-Object SessionId -eq \$runnerSession/);
	assert.match(script, /\$setupProcesses \| Stop-Process -Force/);
	assert.match(script, /while \(\[DesktopShell\]::FindWindow\('Shell_TrayWnd'.*\) \{\s+if \(\(Get-Date\) -gt \$deadline\) \{\s+throw /);
});

test("Windows desktop setup fetches only the pinned helper for manually selected tags missing it", () => {
	for (const source of [job(workflow, "build"), job(windowDiagnosticWorkflow, "test")]) {
		const checkout = stepsUsingPattern(source, /^actions\/checkout@/).find(step => step.includes("id: legacyDesktop"));
		assert.match(checkout, /ref: \$\{\{ github\.workflow_sha \}\}/);
		assert.match(checkout, /persist-credentials: false/);
		assert.match(checkout, /path: \.ci-windows-desktop\s+sparse-checkout: \/scripts\/prepare-windows-desktop\.ps1\s+sparse-checkout-cone-mode: false/);
		assert.match(source, /if \('\$\{\{ steps\.legacyDesktop\.outcome \}\}' -eq 'success'\) \{\s+& \.\/\.ci-windows-desktop\/scripts\/prepare-windows-desktop\.ps1\s+\} else \{\s+& \.\/scripts\/prepare-windows-desktop\.ps1/);
		const condition = checkout.match(/^        if: (.+)$/m)[1];
		for (const event_name of ["workflow_dispatch", "push"]) {
			for (const hash of ["", "present"]) {
				const enabled = evaluateWorkflowExpression(`\${{ ${condition} }}`, {
					matrix: { platform: "win32", arch: "arm64" }, runner: { os: "Windows" },
					inputs: { ref: "refs/tags/v1" }, github: { event_name }, hashFiles: file => {
						assert.equal(file, "scripts/prepare-windows-desktop.ps1");
						return hash;
					},
				});
				assert.equal(enabled, event_name === "workflow_dispatch" && !hash);
			}
		}
	}
});

test("pure release checks run once per OS while native and built-artifact gates retain both architectures", () => {
	const build = job(workflow, "build");
	for (const name of [
		"Test Kitchen artifact contracts", "Test complete-platform CEF version selection",
		"Test spell-check ownership contract", "Test host WebView delivery and RPC backpressure",
		"Typecheck Kitchen against local devkit", "Test release toolchain provenance contract",
		"Test Kitchen AUTO_RUN exit propagation", "Test Kitchen renderer requirements",
		"Test Kitchen result summary", "Test Kitchen quit exit codes",
	]) {
		const condition = namedStep(build, name).match(/^        if: (.+)$/m)?.[1];
		assert.ok(condition, `${name} must select the primary architecture on each OS`);
		for (const matrix of releaseBuildTargets) {
			const expression = condition.startsWith("${{") ? condition : `\${{ ${condition} }}`;
			assert.equal(evaluateWorkflowExpression(expression, { matrix, cancelled: () => false }),
				primaryBuildTargets.has(`${matrix.platform}-${matrix.arch}`), `${name}: ${matrix.os}`);
			if (condition.includes("cancelled()")) {
				assert.equal(evaluateWorkflowExpression(expression, { matrix, cancelled: () => true }), false);
			}
		}
	}
	for (const name of [
		"Test npm bootstrap and release tooling", "Prepare Kitchen against local devkit",
		"Test portable CEF find behavior", "Test CEF remote debugging policy",
		"Test Rust Kitchen callback isolation", "Test Go Kitchen callback isolation",
		"Test Zig Kitchen callback isolation", "Test unattended installation with native release artifacts",
		"Test launcher application argument forwarding", "Verify pinned Hutch and Cottontail provenance",
	]) {
		assert.doesNotMatch(namedStep(build, name), /^\s+(?:if|continue-on-error):/m,
			`${name} must still validate every built architecture`);
	}
});

test("all CI workflows exclude Cottontail execution without removing shipped runtime provenance", () => {
	const directory = new URL("../../.github/workflows/", import.meta.url);
	for (const filename of readdirSync(directory).filter(name => name.endsWith(".yml"))) {
		const source = readFileSync(new URL(filename, directory), "utf8");
		assert.match(source, /^env:\n  ELECTROBUN_CI_EXCLUDE_COTTONTAIL: '1'\n  HUTCH_RUNTIME: bun$/m, filename);
		assert.doesNotMatch(source,
			/--with=[^\n]*cottontail:|--runtime=cottontail|--backend=cottontail|hutch test:macos-(?:runtime-regressions|expanded-cottontail-lifecycle|window-input-os)\b/,
			`${filename} cannot explicitly launch an excluded runtime or a task that hardcodes it`);
	}
	assert.match(workflow, /EXPECTED_PAIRED_COTTONTAIL_VERSION:/);
	assert.match(workflow, /name: Verify pinned Hutch and Cottontail provenance/);
	assert.match(namedStep(job(workflow, "build"), "Verify template toolchain compatibility"),
		/^        run: node package\/scripts\/verify-release-toolchain\.mjs --template-pairing --bun-only$/m,
		"template pin compatibility must accept the explicit Bun CI runtime without executing Cottontail");
	assert.match(namedStep(job(workflow, "build"), "Verify pinned Hutch and Cottontail provenance"),
		/^        run: node \.\.\/package\/scripts\/verify-release-toolchain\.mjs --bun-only$/m,
		"artifact provenance must use the Bun-only execution mode while retaining runtime metadata checks");
});

const standaloneNamespaceRoutes = {
	"ubuntu-24.04": "namespace-profile-linux-x64",
	"ubuntu-24.04-arm": "namespace-profile-linux-arm",
};
const namespaceRoutes = {
	...standaloneNamespaceRoutes,
	"macos-26": "namespace-profile-macos-arm",
	"windows-2022": "namespace-profile-win-x64",
};
const releaseWorkflowNames = new Set([
	"windows-core-sync.yml",
	"release.yml", "ui-core.yml", "test-vm.yml", "desktop-smoke.yml", "spark-cross-bundle.yml", "warren.yml",
]);

function workflowRunnerCases(source) {
	return [...source.matchAll(/^  ([\w-]+):\s*$/gm)].flatMap(([, name]) => {
		const header = job(source, name).split(/^    steps:/m)[0];
		const routing = header.match(/^    runs-on: (.+)$/m)?.[1];
		if (!routing) return [];
		if (!header.includes("      matrix:")) return [{ name, routing, matrix: null }];
		const alternatives = [...header.matchAll(/'(\[\{[^']+\}\])'/g)]
			.flatMap(([, json]) => JSON.parse(json));
		const staticRows = [...header.matchAll(/^          - (?:\{ )?(runner|os): ([\w.-]+)/gm)]
			.map(([, field, value]) => ({ [field]: value }));
		const rows = [...alternatives, ...staticRows];
		assert.ok(rows.length > 0, `${name} must have auditable matrix targets`);
		return rows.map(matrix => ({ name, routing, matrix }));
	});
}

for (const filename of [
	"release.yml", "ui-core.yml", "test-vm.yml", "desktop-smoke.yml", "spark-cross-bundle.yml",
	"source-desktop-smoke.yml", "template-acceptance.yml", "runtime-smoke.yml",
	"macos-display-helper.yml", "native-installer-lifecycle.yml",
	"launcher-stdio.yml", "windows-native-harness.yml",
]) {
	const source = readFileSync(new URL(`../../.github/workflows/${filename}`, import.meta.url), "utf8");
	const routes = releaseWorkflowNames.has(filename) ? namespaceRoutes : standaloneNamespaceRoutes;
	test(`${filename} routes matrix targets without substituting unsupported native platforms`, () => {
		const cases = workflowRunnerCases(source).filter(({ matrix }) => matrix);
		assert.ok(cases.length > 0, "the workflow's actual matrix rows must be checked");
		for (const { name, routing, matrix } of cases) {
			const logicalRunner = matrix.runner ?? matrix.os;
			assert.ok(logicalRunner, `${name} matrix row has no platform identity`);
			assert.equal(evaluateWorkflowExpression(routing, { matrix }).split(";")[0],
				routes[logicalRunner] ?? logicalRunner,
				`${name}: ${logicalRunner} must preserve native architecture and its configured OS image`);
		}
	});
}

test("each native OS/architecture uses one provider throughout the release workflow graph", () => {
	const directory = new URL("../../.github/workflows/", import.meta.url);
	const providers = new Map();
	const namespaceTargets = new Set(["linux-x64", "linux-arm64", "macos-arm64", "windows-x64"]);
	for (const filename of releaseWorkflowNames) {
		const source = readFileSync(new URL(filename, directory), "utf8");
		for (const [, dependency] of source.matchAll(/^    uses: \.\/\.github\/workflows\/([^\s]+)$/gm)) {
			assert.ok(releaseWorkflowNames.has(dependency), `${filename}: reusable workflow ${dependency} must be audited`);
		}
		for (const { name, routing, matrix } of workflowRunnerCases(source)) {
			const selected = evaluateWorkflowExpression(routing, { matrix });
			const logical = matrix?.runner ?? matrix?.os ?? selected;
			let target;
			if (logical.startsWith("ubuntu-") || logical.startsWith("namespace-profile-linux-")) {
				target = /arm/.test(logical) ? "linux-arm64" : "linux-x64";
			} else if (logical.startsWith("macos-")) {
				target = logical.endsWith("-intel") ? "macos-x64" : "macos-arm64";
			} else if (logical.startsWith("windows-")) {
				target = logical.endsWith("-arm") ? "windows-arm64" : "windows-x64";
			}
			assert.ok(target, `${filename}/${name}: unaudited target ${logical}`);
			const provider = selected.startsWith("namespace-") || selected.startsWith("nscloud-")
				? "namespace" : "github";
			const expected = namespaceTargets.has(target) ? "namespace" : "github";
			assert.equal(provider, expected, `${filename}/${name}: ${target} provider must be consistent`);
			if (!providers.has(target)) providers.set(target, new Set());
			providers.get(target).add(provider);
		}
	}
	assert.equal(providers.size, 6, "all six native OS/architecture targets must be audited");
	for (const [target, selected] of providers) {
		assert.equal(selected.size, 1, `${target} must not mix providers within the release graph`);
	}
});

test("every Namespace Windows release job verifies archive capabilities before its workload", () => {
	let auditedJobs = 0;
	for (const filename of releaseWorkflowNames) {
		const source = readFileSync(new URL(`../../.github/workflows/${filename}`, import.meta.url), "utf8");
		const cases = workflowRunnerCases(source);
		const names = new Set(cases.filter(({ routing, matrix }) =>
			evaluateWorkflowExpression(routing, { matrix }).split(";")[0] === "namespace-profile-win-x64").map(({ name }) => name));
		for (const name of names) {
			const body = job(source, name);
			const setup = namedStep(body, "Set up native Windows archive tooling");
			assert.match(setup, /uses: \.\/\.github\/actions\/setup-windows-tar/);
			const condition = setup.match(/^        if: (.+)$/m)[1];
			for (const { matrix } of cases.filter(entry => entry.name === name)) {
				const logical = matrix.runner ?? matrix.os;
				const os = logical.startsWith("windows-") ? "Windows" : logical.startsWith("macos-") ? "macOS" : "Linux";
				for (const environment of ["self-hosted", "github-hosted"]) {
					assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { matrix, runner: { os, environment } }),
						logical === "windows-2022" && environment === "self-hosted",
						`${filename}/${name}: archive setup must only affect Namespace Windows x64`);
				}
			}
			const nodeSetup = body.indexOf("uses: actions/setup-node@");
			const archiveSetup = body.indexOf("name: Set up native Windows archive tooling");
			assert.ok(nodeSetup >= 0 && nodeSetup < archiveSetup, "archive verification needs the configured Node runtime");
			const hutchSetup = body.indexOf("uses: ./.github/actions/install-hutch");
			if (hutchSetup >= 0) assert.ok(archiveSetup < hutchSetup, "archive setup must precede toolchain vendoring");
			auditedJobs++;
		}
	}
	assert.equal(auditedJobs, 8, "audit all eight Namespace Windows jobs in the release graph");
});

test("Namespace VM routing preserves Linux navigation stress and Windows updater settings", () => {
	const vmJob = job(windowDiagnosticWorkflow, "test");
	const matrixExpression = vmJob.match(/^        include: (.+)$/m)[1];
	const rows = evaluateWorkflowExpression(matrixExpression, { inputs: {} });
	assert.equal(rows.length, 6, "release validation must retain all six native targets");
	const env = (name, matrix, signing = "0") => evaluateWorkflowExpression(
		vmJob.match(new RegExp(`^      ${name}: (.+)$`, "m"))[1],
		{ matrix, vars: { ELECTROBUN_WINDOWS_SIGNING_TESTS: signing } },
	);
	for (const matrix of rows) {
		const linux = matrix.runner.startsWith("ubuntu-");
		const windows = matrix.runner.startsWith("windows-");
		assert.equal(env("ELECTROBUN_NAVIGATION_STRESS_ROUNDS", matrix), linux ? "30" : "1");
		assert.equal(env("ELECTROBUN_TRACE_CEF_NAVIGATION", matrix), linux ? "1" : "0");
		assert.equal(env("ELECTROBUN_UPDATER_E2E_RELAUNCH_TIMEOUT_MS", matrix), windows ? "900000" : "300000");
		assert.equal(env("ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING", matrix), "0");
		assert.equal(env("ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING", matrix, "1"), windows ? "1" : "0");
	}
});

test("GitHub image cleanup never deletes toolchains or caches from Namespace runners", () => {
	for (const filename of ["release.yml", "test-vm.yml", "source-desktop-smoke.yml"]) {
		const source = readFileSync(new URL(`../../.github/workflows/${filename}`, import.meta.url), "utf8");
		for (const [os, platform] of [["Linux", "linux"], ["macOS", "darwin"]]) {
			const cleanup = namedStep(source, `Free disk space (${os})`);
			const condition = cleanup.match(/^        if: (.+)$/m)[1];
			for (const environment of ["github-hosted", "self-hosted"]) {
				assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, {
					runner: { os, environment }, matrix: { platform },
				}), environment === "github-hosted", `${filename}: ${os} cleanup on ${environment}`);
			}
		}
	}
});

test("Namespace compiler caches retain Linux identities and share desktop generations across release tags", () => {
	const identities = new Set();
	for (const [source, jobName, family] of [[workflow, "build", "build"], [windowDiagnosticWorkflow, "test", "vm"]]) {
		const routing = job(source, jobName).match(/^    runs-on: (.+)$/m)[1];
		for (const [logical, expectedTag] of [
			["ubuntu-24.04", `electrobun-linux-x64-${family}-v1`],
			["ubuntu-24.04-arm", `electrobun-linux-arm64-${family}-v1`],
			["macos-26", "electrobun-macos-arm64-native-v2"],
			["windows-2022", "electrobun-windows-x64-native-v2"],
		]) {
			const matrix = { runner: logical, os: logical };
			const first = evaluateWorkflowExpression(routing, { matrix, github: { ref: "refs/tags/v2.0.9-beta.3", sha: "first" } });
			const second = evaluateWorkflowExpression(routing, { matrix, github: { ref: "refs/tags/v2.0.9-beta.4", sha: "second" } });
			assert.equal(first, second, "different beta tags must address the same compiler cache");
			assert.equal(first, `${namespaceRoutes[logical]};overrides.cache-tag=${expectedTag}`);
			identities.add(first.split(";overrides.cache-tag=")[1]);
		}
		for (const logical of ["macos-15-intel", "windows-11-arm"]) {
			assert.equal(evaluateWorkflowExpression(routing, { matrix: { runner: logical, os: logical } }), logical,
				"GitHub fallback targets must not request Namespace cache volumes");
		}
	}
	assert.equal(identities.size, 6, "preserve four Linux family tags and share one build/VM tag per desktop target");
});

test("UI and desktop smoke cache families survive release tag changes without sharing snapshots", () => {
	const identities = new Set();
	for (const [filename, jobName, family] of [
		["ui-core.yml", "test", "ui"], ["desktop-smoke.yml", "smoke", "smoke"],
	]) {
		const source = readFileSync(new URL(`../../.github/workflows/${filename}`, import.meta.url), "utf8");
		const routing = job(source, jobName).match(/^    runs-on: (.+)$/m)[1];
		for (const [logical, target] of [
			["ubuntu-24.04", "linux-x64"], ["ubuntu-24.04-arm", "linux-arm64"],
			["macos-26", "macos-arm64"], ["windows-2022", "windows-x64"],
		]) {
			const matrix = { runner: logical, platform: target };
			const contexts = [
				{ ref: "refs/tags/v2.0.9-beta.18", sha: "first" },
				{ ref: "refs/tags/v2.0.9-beta.19", sha: "second" },
				{ ref: "refs/heads/cache-validation", sha: "third" },
			];
			const selected = contexts.map(github => evaluateWorkflowExpression(routing, { matrix, github }));
			const expected = `${namespaceRoutes[logical]};overrides.cache-tag=electrobun-${target}-${family}-v1`;
			assert.ok(selected.every(value => value === expected),
				`${filename}: ${target} must reuse one explicit cache across tags and diagnostic branches`);
			assert.ok(!identities.has(expected), "concurrent UI and smoke jobs must retain independent cache snapshots");
			identities.add(expected);
		}
		for (const logical of ["macos-15-intel", "windows-11-arm"]) {
			assert.equal(evaluateWorkflowExpression(routing, { matrix: { runner: logical } }), logical,
				`${filename}: unsupported Namespace targets must keep their GitHub runners`);
		}
	}
	assert.equal(identities.size, 8, "each of the four Namespace targets needs separate UI and smoke cache families");
});

function validateDesktopSmokeCacheRouting(source) {
	const body = job(source, "smoke");
	const routing = body.match(/^    runs-on: (.+)$/m)[1];
	const rows = evaluateWorkflowExpression(body.match(/^        include: (.+)$/m)[1], { inputs: {} });
	const cases = [
		{ name: "release tag", event: "push", inputs: { version: "2.0.9-beta.20" } },
		{ name: "full manual", event: "workflow_dispatch", inputs: { scenarios: "all" } },
		{ name: "manual default", event: "workflow_dispatch", inputs: {} },
		{ name: "manual empty", event: "workflow_dispatch", inputs: { scenarios: "" } },
		{ name: "manually dispatched release calling reusable smoke", event: "workflow_dispatch", inputs: { version: "2.0.9-beta.20" } },
		{ name: "non-manual subset input", event: "push", inputs: { scenarios: "kitchen-native-ui" } },
		{ name: "focused Kitchen", event: "workflow_dispatch", inputs: { scenarios: "kitchen-native-ui" }, focused: true },
		{ name: "focused compiler templates", event: "workflow_dispatch", inputs: { scenarios: "zig-wgpu,go-maze-wgpu" }, focused: true },
	];
	assert.equal(rows.length, 6, "exercise all four Namespace targets and both GitHub fallbacks");
	for (const matrix of rows) {
		for (const scenario of cases) {
			const selected = evaluateWorkflowExpression(routing, { matrix, inputs: scenario.inputs,
				github: { event_name: scenario.event, ref: "refs/tags/v2.0.9-beta.20" } });
			const profile = namespaceRoutes[matrix.runner];
			const expected = profile
				? `${profile};overrides.cache-tag=electrobun-${matrix.platform}-smoke${scenario.focused ? "-focused" : ""}-v1`
				: matrix.runner;
			assert.equal(selected, expected, `${scenario.name}: ${matrix.platform} must select its intended cache family`);
		}
	}
}

test("focused manual smoke diagnostics cannot update full-suite cache generations", () => {
	validateDesktopSmokeCacheRouting(publishedSmokeWorkflow);
});

test("focused smoke routing rejects treating absent reusable inputs as a subset", () => {
	const changed = publishedSmokeWorkflow.replace(
		"github.event_name == 'workflow_dispatch' && inputs.scenarios && inputs.scenarios != 'all'",
		"github.event_name == 'workflow_dispatch' && inputs.scenarios != 'all'",
	);
	assert.notEqual(changed, publishedSmokeWorkflow);
	assert.throws(() => validateDesktopSmokeCacheRouting(changed), { code: "ERR_ASSERTION" });
});

test("UI caching selects one cache backend and preserves fresh test execution", () => {
	const source = readFileSync(new URL("../../.github/workflows/ui-core.yml", import.meta.url), "utf8");
	const body = job(source, "test");
	const setup = stepsUsingPattern(body, /^mlugg\/setup-zig@/)[0];
	const mount = namedStep(body, "Reuse Namespace UI compiler work");
	const archiveCache = setup.match(/^          use-cache: (.+)$/m)[1];
	const volumeCache = mount.match(/^        if: (.+)$/m)[1];
	for (const name of ["nsc-runner-example", "GitHub Actions 12", "other-self-hosted-runner"]) {
		const context = { runner: { name } };
		assert.equal(evaluateWorkflowExpression(archiveCache, context), !name.startsWith("nsc-runner-"));
		assert.equal(evaluateWorkflowExpression(`\${{ ${volumeCache} }}`, context), name.startsWith("nsc-runner-"));
	}
	assert.ok(body.indexOf(setup) < body.indexOf(mount),
		"Namespace cache paths must be selected after setup-zig exports its own path defaults");
	const tests = namedStep(body, "Test");
	assert.doesNotMatch(tests, /^        if:/m, "warm compiler caches must not skip the test step");
	const build = readFileSync(new URL("../src/ui-core/build.zig", import.meta.url), "utf8");
	assert.match(build, /run_tests\.has_side_effects\s*=\s*true\s*;/,
		"Zig must execute the test binary even when compiler outputs are reusable");
	const record = namedStep(body, "Record successful UI compiler cache");
	const condition = record.match(/^        if: (.+)$/m)[1];
	for (const name of ["nsc-runner-example", "GitHub Actions 12"]) {
		for (const succeeded of [true, false]) {
			assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { runner: { name }, success: () => succeeded }),
				succeeded && name.startsWith("nsc-runner-"), "failed tests must not mark a cache population successful");
		}
	}
	assert.ok(body.indexOf(record) > body.indexOf(namedStep(body, "Build release library")),
		"cache success requires both the test and library build to finish");
});

test("published desktop cache setup is limited to the four Namespace targets", () => {
	const body = job(publishedSmokeWorkflow, "smoke");
	const mount = namedStep(body, "Cache desktop compiler toolchains on Namespace");
	const condition = mount.match(/^        if: (.+)$/m)[1];
	const targets = evaluateWorkflowExpression(body.match(/^        include: (.+)$/m)[1], { inputs: {} });
	for (const matrix of targets) {
		for (const environment of ["self-hosted", "github-hosted"]) {
			assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { matrix, runner: { environment } }),
				environment === "self-hosted" && Object.hasOwn(namespaceRoutes, matrix.runner),
				`${matrix.platform}: the cache must not change GitHub acceptance jobs`);
		}
	}
	for (const platform of ["Linux", "macOS", "Windows"]) {
		assert.ok(body.indexOf(mount) < body.indexOf(namedStep(body, `Smoke published templates (${platform})`)),
			`${platform}: mount compiler inputs before running the fresh published-app scenarios`);
	}
});

test("Namespace cache mounting follows dependency setup and does not cache test outputs", () => {
	const action = readFileSync(new URL("../../.github/actions/namespace-build-cache/action.yml", import.meta.url), "utf8");
	assert.match(action, /namespacelabs\/nscloud-cache-action@[a-f0-9]{40}/);
	const pathBlocks = [...action.matchAll(/^        path: \|\n((?:          [^\n]*\n)+)/gm)];
	assert.equal(pathBlocks.length, 2, "audit both the legacy Linux and new desktop mount paths");
	for (const [index, [, block]] of pathBlocks.entries()) {
		const paths = block.split("\n").map(line => line.trim()).filter(Boolean);
		const localPaths = ["core", "ui-core", "launcher", "extractor"].map(name =>
			`package/src/${name}/.zig-cache${index === 0 ? "" : "/compiler"}`);
		const globalPath = index === 0 ? "${{ steps.paths.outputs.zig-global }}"
			: "${{ steps.macos-paths.outputs.zig-global || steps.windows-paths.outputs.zig-global }}";
		assert.deepEqual(paths, ["package/vendors", globalPath, ...localPaths], index === 0
			? "preserve all six legacy Linux mounts"
			: "desktop mounts retain each complete compiler cache while keeping .zig-cache parents and runtime tmp ordinary and fresh");
		assert.ok(paths.every(path => !path.startsWith("package/vendors/")), "vendor replacement must not remove a mount point");
		assert.ok(paths.every(path => !/(?:^|\/)(?:dist|build|artifacts|zig-out|test-results|\.cottontail-tmp|_temp|tmp|args)(?:\/|$)/.test(path)), "packaged apps and test outputs must remain fresh");
	}
	for (const [source, jobName] of [[workflow, "build"], [windowDiagnosticWorkflow, "test"]]) {
		const body = job(source, jobName);
		const mountPosition = body.indexOf("name: Configure Namespace compiler and dependency cache");
		for (const prerequisite of ["uses: actions/checkout@", "uses: actions/setup-node@", "uses: ilammy/msvc-dev-cmd@", "name: Install Linux build dependencies"]) {
			const position = body.indexOf(prerequisite);
			assert.ok(position >= 0 && position < mountPosition, `${jobName}: cache preparation requires ${prerequisite} first`);
		}
		const firstConsumer = body.indexOf(jobName === "build" ? "name: Build for ${{ matrix.platform_name }}-${{ matrix.arch }}" : "name: Install dependencies");
		assert.ok(firstConsumer > mountPosition, `${jobName}: mount before native builds consume vendors and compiler caches`);
		const setup = namedStep(body, "Configure Namespace compiler and dependency cache");
		const condition = setup.match(/^        if: (.+)$/m)[1];
		for (const row of releaseBuildTargets) {
			const matrix = { ...row, runner: row.os };
			const os = { linux: "Linux", darwin: "macOS", win32: "Windows" }[row.platform];
			for (const environment of ["self-hosted", "github-hosted"]) {
				assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { matrix, runner: { os, environment } }),
					row.platform === "linux" || (environment === "self-hosted" && ["macos-26", "windows-2022"].includes(row.os)),
					`${jobName}: preserve Linux behavior and only add the two Namespace desktop targets`);
			}
		}
	}
});

test("desktop cache mounts pin the corrected CLI without changing the Linux backend", () => {
	const action = readFileSync(new URL("../../.github/actions/namespace-build-cache/action.yml", import.meta.url), "utf8");
	const steps = action.split(/^    - /m).slice(1);
	const byId = id => {
		const step = steps.find(step => new RegExp(`^      id: ${id}$`, "m").test(step));
		assert.ok(step, `missing cache action step ${id}`);
		return step;
	};
	const linux = byId("volumes");
	const desktop = byId("desktop-volumes");
	assert.doesNotMatch(linux, /spacectl-(?:version|system-binary):/, "retain the established Linux backend selection");
	assert.match(linux, /\$\{\{ steps\.paths\.outputs\.zig-global \}\}/);
	assert.match(desktop, /^        spacectl-version: '0\.12\.4'$/m);
	assert.match(desktop, /^        spacectl-system-binary: ignore$/m,
		"the Windows relative-path fix must not be bypassed by an older image binary");
	assert.match(desktop, /\$\{\{ steps\.macos-paths\.outputs\.zig-global \|\| steps\.windows-paths\.outputs\.zig-global \}\}/);
	assert.doesNotMatch(byId("paths"), /ZIG_LOCAL_CACHE_DIR/, "Linux compiler cache selection stays unchanged");
	assert.match(byId("macos-paths"), /echo 'ZIG_LOCAL_CACHE_DIR=\.zig-cache\/compiler' >> "\$GITHUB_ENV"/);
	const macRuntime = steps.find(step => step.startsWith("name: Prepare ordinary macOS runtime fixture directories\n"));
	assert.ok(macRuntime && action.indexOf(macRuntime) < action.indexOf(desktop), "initialize ordinary macOS runtime roots before mounting compiler children");
	assert.match(macRuntime, /initializeDesktopRuntimeRoots\(process\.cwd\(\), process\.env\.NSC_CACHE_PATH\)/);
	assert.match(byId("windows-paths"), /windows-cache\.ps1'\) -Mode initialize/);
	const windowsHelper = readFileSync(new URL("../../.github/actions/namespace-build-cache/windows-cache.ps1", import.meta.url), "utf8");
	const windowsInitialize = windowsHelper.slice(windowsHelper.indexOf("if ($Mode -eq 'initialize') {"), windowsHelper.indexOf("if ($Mode -eq 'identity') {"));
	assert.match(windowsInitialize, /Initialize-RuntimeDirectories \$paths\.runtimePaths/);
	assert.match(windowsInitialize, /AppendAllText\(\$env:GITHUB_ENV, "ZIG_LOCAL_CACHE_DIR=\.zig-cache\/compiler`n"/,
		"Windows must export the same relative per-project compiler path as macOS");
	for (const os of ["Linux", "macOS", "Windows"]) {
		for (const [step, enabled] of [[linux, os === "Linux"], [desktop, os !== "Linux"]]) {
			const condition = step.match(/^      if: (.+)$/m)[1];
			assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, { runner: { os } }), enabled);
		}
		const paths = byId({ Linux: "paths", macOS: "macos-paths", Windows: "windows-paths" }[os]);
		assert.match(paths, /ELECTROBUN_NAMESPACE_BUILD_CACHE=1/, "all participating runners mark cache ownership before cleanup");
		assert.ok(action.indexOf(paths) < action.indexOf(os === "Linux" ? linux : desktop), "resolve platform paths before mounting");
	}
	const windowsAccess = steps.find(step => step.startsWith("name: Verify Windows desktop cache access\n"));
	const windowsPrepare = steps.find(step => step.startsWith("name: Validate Windows cached dependencies and report previous provenance\n"));
	assert.ok(windowsAccess && windowsPrepare);
	assert.match(windowsAccess, /windows-cache\.ps1'\) -Mode grant-access/);
	assert.ok(action.indexOf(desktop) < action.indexOf(windowsAccess) && action.indexOf(windowsAccess) < action.indexOf(windowsPrepare),
		"the interactive Windows user must prove access to mounted paths before dependency preparation");
});

test("Namespace cache provenance records only successful workloads and retains failure receipts", () => {
	for (const [source, jobName, family] of [[workflow, "build", "build"], [windowDiagnosticWorkflow, "test", "vm"]]) {
		const body = job(source, jobName);
		const record = namedStep(body, "Record successful Namespace cache population");
		const condition = record.match(/^        if: (.+)$/m)[1];
		assert.match(record, new RegExp(`ELECTROBUN_CACHE_JOB: ${family}`));
		assert.match(record, /run: node package\/scripts\/namespace-build-cache\.mjs record/);
		assert.doesNotMatch(record, /shell:.*ci-desktop-shell/, "record in the runner context that owns the mounted cache");
		for (const platform of ["linux", "darwin", "win32"]) {
			for (const enabled of ["", "1"]) {
				for (const succeeded of [true, false]) {
					assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, {
						matrix: { platform }, runner: { os: { linux: "Linux", darwin: "macOS", win32: "Windows" }[platform] },
						env: { ELECTROBUN_NAMESPACE_BUILD_CACHE: enabled }, success: () => succeeded,
					}), succeeded && (platform === "linux" || enabled === "1"), `${family}: failed or unconfigured desktop jobs must not bless a cache`);
				}
			}
		}
		const recordPosition = body.indexOf("name: Record successful Namespace cache population");
		assert.equal((body.slice(recordPosition).match(/^        run:/gm) ?? []).length, 1,
			"cache success must be recorded after all workload commands");
		const evidence = namedStep(body, jobName === "build" ? "Upload Namespace cache evidence" : "Upload test diagnostics");
		assert.match(evidence, /if: always\(\)/, "failure diagnostics must still upload");
		if (jobName === "build") {
			const evidenceCondition = evidence.match(/^        if: (.+)$/m)[1];
			for (const row of releaseBuildTargets) {
				for (const environment of ["github-hosted", "self-hosted"]) {
					assert.equal(evaluateWorkflowExpression(`\${{ ${evidenceCondition} }}`, {
						matrix: row, runner: { environment }, always: () => true, success: () => false,
					}), row.platform === "linux" || (environment === "self-hosted" && ["macos-26", "windows-2022"].includes(row.os)),
					"every Namespace cache target must retain receipts even when preparation or its workload fails");
				}
			}
		}
		assert.match(evidence, /\$\{\{ runner\.temp \}\}\/electrobun-namespace-cache\/$/m,
			"retain the complete receipt directory, including Windows access and toolchain proof");
	}
	assert.match(namedStep(job(workflow, "build"), "Upload Namespace cache evidence"),
		/name: namespace-cache-\$\{\{ matrix\.platform_name \}\}-\$\{\{ matrix\.arch \}\}-build/);
});

test("Namespace volumes avoid duplicate archive caching and survive release cleanup", () => {
	const build = job(workflow, "build");
	for (const name of ["Restore static CEF wrapper", "Cache core build dependencies", "Cache process_helper binary"]) {
		const condition = namedStep(build, name).match(/^        if: (.+)$/m)[1];
		for (const row of releaseBuildTargets) {
			const enabled = ["macos-26", "windows-2022"].includes(row.os) ? "1" : "";
			assert.equal(evaluateWorkflowExpression(`\${{ ${condition} }}`, {
				matrix: row, env: { ELECTROBUN_NAMESPACE_BUILD_CACHE: enabled },
			}), row.platform !== "linux" && enabled !== "1", `${name}: Namespace must not restore overlapping archive caches`);
		}
	}
	const cleanup = namedStep(build, "Clean up after artifact upload");
	assert.match(cleanup, /if \[\[ "\$RUNNER_OS" != Linux && "\$\{ELECTROBUN_NAMESPACE_BUILD_CACHE:-0\}" != 1 \]\]; then\s+rm -rf package\/vendors\/cef\s+fi/);
	assert.doesNotMatch(cleanup, /rm[^\n]*(?:package\/vendors(?:\s|$)|\.zig-cache|\.cache\/zig)/,
		"cleanup must preserve cache roots and compiler-managed outputs");
});

test("Intel image changes invalidate only its compiled CEF and process helper caches", () => {
	const build = job(workflow, "build");
	const format = (template, value) => template.replace("{0}", value);
	const wrapper = namedStep(build, "Restore static CEF wrapper");
	assert.match(wrapper, /uses: \.\/\.github\/actions\/cef-wrapper/);
	assert.match(wrapper, /image: \$\{\{ matrix\.os \}\}/);
	assert.match(namedStep(build, "Build for ${{ matrix.platform_name }}-${{ matrix.arch }}"),
		/ELECTROBUN_CEF_WRAPPER_KEY: .*outputs.hit == 'true' && steps.cef-wrapper.outputs.key/);
	const name = "Cache process_helper binary";
	const key = namedStep(build, name).match(/^          key: (.+)$/m)?.[1];
	assert.ok(key);
	const suffix = key.match(/(\$\{\{ matrix\.platform == 'darwin'[^\n]+\}\})$/)?.[1];
	assert.ok(suffix, `${name} must distinguish the Intel image`);
	for (const matrix of releaseBuildTargets) {
		assert.equal(evaluateWorkflowExpression(suffix, { matrix, format }),
			matrix.platform === "darwin" && matrix.arch === "x64" ? `-${matrix.os}` : "",
			`${name}: unrelated targets must keep their existing cache identity`);
	}
	const intel = releaseBuildTargets.find(matrix => matrix.platform === "darwin" && matrix.arch === "x64");
	assert.notEqual(evaluateWorkflowExpression(suffix, { matrix: intel, format }),
		evaluateWorkflowExpression(suffix, { matrix: { ...intel, os: "macos-26-intel" }, format }));
	assert.doesNotMatch(namedStep(build, "Cache core build dependencies"), /matrix\.os/,
		"pinned downloaded dependencies do not need image invalidation");
});

test("Spark launch runners check out the Windows archive action and its tooling", () => {
	const spark = readFileSync(new URL("../../.github/workflows/spark-cross-bundle.yml", import.meta.url), "utf8").replace(/\r\n/g, "\n");
	const launch = job(spark, "launch");
	const setup = namedStep(launch, "Set up native Windows archive tooling");
	assert.match(setup, /uses: \.\/\.github\/actions\/setup-windows-tar/);
	const checkout = launch.slice(0, launch.indexOf("      - name: Set up native Windows archive tooling"));
	assert.match(checkout, /uses: actions\/checkout@/);
	if (checkout.includes("sparse-checkout:")) {
		for (const path of [".github/actions", "scripts", "package/scripts"]) {
			assert.ok(checkout.split("\n").some(line => line.trim() === path), "Missing " + path);
		}
	}
});
