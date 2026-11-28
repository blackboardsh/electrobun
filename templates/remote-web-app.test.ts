import { describe, expect, test } from "bun:test";
import { navigationRulesFor } from "./remote-web-app/src/shared/hosted-app";

describe("hosted app navigation configuration", () => {
	test("defaults to denying navigation outside the exact home origin", () => {
		expect(navigationRulesFor("https://app.example.com/dashboard?next=https://other.example/")).toEqual([
			"^*", "https://app.example.com/*",
		]);
	});
	test("allows explicit sign-in origins and preserves nondefault ports", () => {
		expect(navigationRulesFor("http://localhost:4321/", [
			"https://login.example.com/", "http://localhost:4321/another-path",
		])).toEqual(["^*", "http://localhost:4321/*", "https://login.example.com/*"]);
	});
	test("rejects custom schemes, credentials and wildcard origins", () => {
		for (const url of ["file:///tmp/page.html", "javascript:alert(1)", "https://user:secret@example.com/", "https://*.example.com/"]) {
			expect(() => navigationRulesFor(url)).toThrow();
			expect(() => navigationRulesFor("https://example.com/", [url])).toThrow();
		}
	});
});
