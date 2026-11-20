import { describe, expect, test } from "bun:test";
import { kitchenWindowsSigning } from "./windows-signing";

describe("Kitchen Windows signing", () => {
	test("requires explicit opt-in even when Azure configuration is present", () => {
		expect(kitchenWindowsSigning({ ELECTROBUN_AZURE_SIGNING_ACCOUNT_NAME: "kitchen" })).toEqual({ codesign: false });
	});
	test("enabled Azure signing stays enabled with missing credentials so Hutch fails closed", () => {
		expect(kitchenWindowsSigning({ ELECTROBUN_WINDOWS_CODESIGN: "1" })).toEqual({
			codesign: true,
			signing: { provider: "azure", endpoint: "", accountName: "", certificateProfileName: "" },
		});
	});
	test("local certificate smoke builds can disable network timestamping", () => {
		expect(kitchenWindowsSigning({
			ELECTROBUN_WINDOWS_CODESIGN: "1",
			ELECTROBUN_WINDOWS_CERTIFICATE_THUMBPRINT: "a".repeat(40),
			ELECTROBUN_WINDOWS_TIMESTAMP_SERVER: "false",
		})).toEqual({
			codesign: true,
			signing: { provider: "certificateStore", certificateThumbprint: "a".repeat(40), timestampServer: false },
		});
	});
	test("passes only Azure public configuration to Hutch", () => {
		expect(kitchenWindowsSigning({
			ELECTROBUN_WINDOWS_CODESIGN: "1",
			ELECTROBUN_AZURE_SIGNING_ENDPOINT: "https://eus.codesigning.azure.net",
			ELECTROBUN_AZURE_SIGNING_ACCOUNT_NAME: "kitchen",
			ELECTROBUN_AZURE_SIGNING_CERTIFICATE_PROFILE_NAME: "release",
			AZURE_CLIENT_SECRET: "never-in-config",
		})).toEqual({
			codesign: true,
			signing: { provider: "azure", endpoint: "https://eus.codesigning.azure.net", accountName: "kitchen", certificateProfileName: "release" },
		});
	});
});
