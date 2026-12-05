#!/usr/bin/env node

import { copyFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../..");

// Use the README from the checked-out release source for both publication and
// integrity checks. Fetching a newer README would change an existing tag's bytes.
export function syncBootstrapReadme(root = repositoryRoot) {
	copyFileSync(join(root, "README.md"), join(root, "npm/electrobun/README.md"));
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	syncBootstrapReadme();
}
