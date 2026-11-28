// The public BrowserView option accepts serialized JSON; webview-tag IPC sends
// the array directly. Validate either representation before creating a view so
// malformed policy cannot silently become unrestricted native navigation.
export function normalizeNavigationRules(
	rules: string | readonly string[] | null | undefined,
): string | null {
	if (rules === null || rules === undefined || rules === "") return null;
	const parsed: unknown = typeof rules === "string" ? JSON.parse(rules) : rules;
	if (!Array.isArray(parsed) || !parsed.every(rule => typeof rule === "string")) {
		throw new TypeError("navigationRules must be a JSON string array");
	}
	return JSON.stringify(parsed);
}
