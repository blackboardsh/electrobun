// A devkit can load the component SDK on demand without making existing
// projects fetch component sources on every cold start.
export const baseSDK = ['index.ts', 'thumper.ts', 'thunder.ts']
export const componentSDK = ['ui.ts', 'reactive.ts', 'reconcile.ts', 'async.ts', 'json.ts', 'lifecycle.ts', 'window-state.ts', 'save-as.ts', 'file-drag.ts', 'url.ts', 'intl.ts']
export const fullSDK = [...baseSDK, ...componentSDK]
