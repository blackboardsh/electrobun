import { validatePublishedManifest } from "./accept-published-bootstrap.mjs";
import { createRequire } from "node:module";
import { copyFileSync, realpathSync, existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { dirname, join, resolve, relative, isAbsolute } from "node:path";
import { fileURLToPath } from "node:url";

const sdk = fileURLToPath(new URL("../../package/", import.meta.url));
const ts = createRequire(join(sdk, "package.json"))("typescript");
const manifest = JSON.parse(readFileSync(join(sdk, "package.json"), "utf8"));

export function buildSdkTypes(target = resolve(sdk, "../npm/electrobun")) {
	const bootstrap = JSON.parse(readFileSync(join(target, "package.json"), "utf8"));
	// Run the public install contract before creating any release artifacts.
	validatePublishedManifest(bootstrap, manifest.version);
	const rootDir = join(sdk, "src");
	const outDir = join(target, "types");
	const rootNames = Object.entries(manifest.exports).map(([name, api]) => {
		const source = api.replace(/^\.\/dist\/api\//, "");
		const declaration = "./types/" + source.replace(/\.ts$/, ".d.ts");
		if (bootstrap.exports[name]?.types !== declaration) throw new Error("Incorrect type export for " + name);
		return join(rootDir, source);
	});
	rootNames.push(fileURLToPath(new URL("./preload.d.ts", import.meta.url)));
	const { config, error } = ts.readConfigFile(join(sdk, "tsconfig.json"), ts.sys.readFile);
	if (error) throw new Error(error.messageText);
	const parsed = ts.parseJsonConfigFileContent({ compilerOptions: config.compilerOptions, files: rootNames }, ts.sys, sdk);
	rmSync(outDir, { recursive: true, force: true });
	const program = ts.createProgram(rootNames, {
		...parsed.options,
		rootDir,
		outDir,
		typeRoots: [join(sdk, "node_modules/@types")],
		types: ["bun"],
		noEmit: false,
		emitDeclarationOnly: true,
		declaration: true,
		noEmitOnError: true,
	});
	const result = program.emit();
	if (parsed.errors.length || result.emitSkipped) {
		throw new Error(ts.formatDiagnostics([...parsed.errors, ...result.diagnostics], {
			getCurrentDirectory: () => sdk, getNewLine: () => "\n", getCanonicalFileName: name => name,
		}));
	}
	// Existing declarations (including the browser's Window augmentation) are inputs only to tsc.
	for (const file of program.getSourceFiles()) {
		if (!file.isDeclarationFile) continue;
		const path = relative(rootDir, file.fileName);
		if (path.startsWith("..") || isAbsolute(path)) continue;
		const destination = join(outDir, path);
		mkdirSync(dirname(destination), { recursive: true });
		copyFileSync(file.fileName, destination);
	}
	for (const { types } of Object.values(bootstrap.exports)) {
		if (types && !existsSync(join(target, types))) throw new Error("Missing declaration " + types);
	}
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) buildSdkTypes();
