import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// A local release preflight can run before the devkit is rebuilt. Exercise
// this checkout even if a different version is still in dist. A CI build
// that provided an out-of-date collection must fail its artifact check.
export function odinTemplateSdk(root, scratch, ci) {
	const entry = "electrobun.odin";
	const source = readFileSync(join(root, "src", "sdks", "odin", entry));
	const built = join(root, "dist", "odin-sdk");
	const folder = join(built, "electrobun");
	const file = join(folder, entry);
	if (existsSync(built)) {
		if (existsSync(file) && readFileSync(file).equals(source) &&
			readdirSync(folder).filter(name => name.endsWith(".odin")).length === 1) {
			return built;
		}
		if (ci) throw new Error("The built Odin SDK does not match the checkout");
	}
	const collection = join(scratch, "odin-sdk");
	mkdirSync(join(collection, "electrobun"), { recursive: true });
	writeFileSync(join(collection, "electrobun", entry), source);
	return collection;
}
