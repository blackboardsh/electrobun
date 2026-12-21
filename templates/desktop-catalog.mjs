import { existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

// These projects use the experimental mobile toolchain. Three are also
// distributed as Spark OS previews through hop-catalog.mjs. Use exact IDs so
// an unrelated desktop project missing hutch.config.ts still fails release.
export const mobileOnlyTemplateIds = Object.freeze([
	"mobile-rust",
	"mobile-zig",
	"spark-mobile",
	"spark-mobile-kitchen-sink",
	"spark-mobile-notes",
	"spark-mobile-webview",
]);

export function desktopTemplateIds(root = import.meta.dirname) {
	return readdirSync(root, { withFileTypes: true })
		.filter(
			(entry) =>
				entry.isDirectory() &&
				!mobileOnlyTemplateIds.includes(entry.name) &&
				existsSync(join(root, entry.name, "electrobun.config.ts")),
		)
		.map((entry) => entry.name)
		.sort();
}
