// The standalone starter can't import styles from the Electrobun checkout.
// Keep its component prefix in sync without replacing the Studio-specific rules.
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const source = new URL("../package/src/ui-core/src/components/electrobun.css", import.meta.url);
const target = new URL("./spark-ui-kitchen-sink/style.css", import.meta.url);
const marker = "/* Studio */";

export function studioStyles(components, template) {
	const start = template.indexOf(marker);
	if (start < 0 || start !== template.lastIndexOf(marker) || (start > 0 && template[start - 1] !== "\n")) {
		throw new Error("Expected one /* Studio */ section in spark-ui-kitchen-sink/style.css");
	}
	const newline = components.includes("\r\n") ? "\r\n" : "\n";
	const separator = components.endsWith("\n") ? newline : newline + newline;
	return components + separator + template.slice(start);
}

export function checkStudioStyles() {
	const template = readFileSync(target, "utf8");
	if (template !== studioStyles(readFileSync(source, "utf8"), template)) {
		throw new Error("Spark Component Studio styles are stale. Run node templates/studio-styles.mjs --write at the repo root.");
	}
}

if (import.meta.main ?? (process.argv[1] === fileURLToPath(import.meta.url))) {
	const [mode, ...extra] = process.argv.slice(2);
	if (extra.length || !["--check", "--write"].includes(mode)) {
		throw new Error("Usage: node templates/studio-styles.mjs --check | --write");
	}
	if (mode === "--write") {
		const template = readFileSync(target, "utf8");
		const next = studioStyles(readFileSync(source, "utf8"), template);
		if (next !== template) writeFileSync(target, next);
	}
	checkStudioStyles();
}
