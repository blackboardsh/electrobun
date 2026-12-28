// Keep BrowserView's optional native entry points together. The type query
// checks new lifecycle exports without loading the desktop library.
type Native = typeof import("../proc/native");
type LifecycleKeys = Extract<keyof Native, `${string}WebviewLifecycle${string}`>;

export const noWebviewLifecycle = {
	onWebviewLifecycle: () => null,
	getWebviewLifecycleState: () => null,
} satisfies Pick<Native, LifecycleKeys>;
