// A release checkout has no bundled preload. Only its string exports are
// consumed internally by the SDK and neither is exposed to npm clients.
declare module "*/preload/.generated/compiled" {
	export const preloadScript: string;
	export const preloadScriptSandboxed: string;
}
