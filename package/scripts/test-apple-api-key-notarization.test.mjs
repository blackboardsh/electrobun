import assert from "node:assert/strict";
import { test } from "node:test";
import { buildEnvironment, redact, requireCredentials } from "./test-apple-api-key-notarization.mjs";

test("Apple-ID credentials cannot satisfy the API-key preflight", () => {
	assert.throws(() => requireCredentials({
		ELECTROBUN_APPLEID: "developer@example.test", ELECTROBUN_APPLEIDPASS: "password", ELECTROBUN_TEAMID: "TEAM",
		MACOS_CERTIFICATE: "certificate", MACOS_CERTIFICATE_PWD: "password", ELECTROBUN_DEVELOPER_ID: "Developer ID",
	}), /ELECTROBUN_APPLEAPIISSUER, ELECTROBUN_APPLEAPIKEY, ELECTROBUN_APPLEAPIKEY_P8/);
});

test("the build receives API authentication without password fallback or local devkit overrides", () => {
	const env = buildEnvironment({
		PATH: "/usr/bin", ELECTROBUN_APPLEAPIISSUER: "issuer", ELECTROBUN_APPLEAPIKEY: "key-id",
		ELECTROBUN_APPLEAPIKEY_P8: "private-key", ELECTROBUN_APPLEAPIKEYPATH: "/old/key",
		ELECTROBUN_APPLEID: "id", ELECTROBUN_APPLEIDPASS: "password", ELECTROBUN_TEAMID: "team",
		MACOS_CERTIFICATE: "certificate", MACOS_CERTIFICATE_PWD: "password", ELECTROBUN_SKIP_NOTARIZATION: "1",
		HUTCH_ELECTROBUN_DEVKIT_ROOT: "/local", HUTCH_ELECTROBUN_DEVKIT_MANIFEST: "/local.json",
	}, "/private/AuthKey.p8");
	assert.deepEqual(env, {
		PATH: "/usr/bin", ELECTROBUN_APPLEAPIISSUER: "issuer", ELECTROBUN_APPLEAPIKEY: "key-id",
		ELECTROBUN_APPLEAPIKEYPATH: "/private/AuthKey.p8", HUTCH_NO_UPDATE_CHECK: "1",
	});
});

test("retained logs redact PEM keys and credential values", () => {
	const pem = "-----BEGIN PRIVATE KEY-----\nsecret-body\n-----END PRIVATE KEY-----";
	const output = redact(`error: ${pem}\npassword=unique-password issuer=issuer-id`, ["unique-password", "issuer-id"]);
	assert(!output.includes("secret-body"));
	assert(!output.includes("unique-password"));
	assert(!output.includes("issuer-id"));
	assert(output.includes("[REDACTED PRIVATE KEY]"));
});
