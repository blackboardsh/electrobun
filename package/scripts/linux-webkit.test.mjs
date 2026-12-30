import { test } from "node:test";
import assert from "node:assert/strict";
import { optionalWebKitHeader, webKitImports } from "./linux-webkit.mjs";

test("CEF optional imports include GObject casts and detect hard JSC references", () => {
	const imports = [
		"webkit_web_view_get_type U", "webkit_web_context_get_default U",
		"jsc_value_to_string U", "JSGlobalContextCreate U", "gtk_widget_show U",
	].join("\n");
	const header = optionalWebKitHeader(imports);
	assert.match(header, /decltype\(&::webkit_web_view_get_type\)/);
	assert.match(header, /dlsym\(handle, "jsc_value_to_string"\)/);
	assert.doesNotMatch(header, /JSGlobalContextCreate|gtk_widget_show/);
	assert.ok(webKitImports(imports).includes("JSGlobalContextCreate"));
	assert.throws(() => optionalWebKitHeader(""));
});
