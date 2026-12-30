import { toCString } from "./ffiCString";
import { DesktopError } from "./windowDisplay";

type SetString = (id: number, bytes: Uint8Array<ArrayBuffer>) => boolean;

export function createWebviewSetup(api: {
	trusted: () => boolean;
	popup: () => SetString | undefined;
	preload: () => SetString | undefined;
	statusBar: () => ((id: number, enabled: boolean) => boolean) | undefined;
}) {
	return {
		assertAvailable(popup: boolean, preload: boolean) {
			if (!api.trusted() || (popup && !api.popup()) || (preload && !api.preload()))
				throw new DesktopError("unavailable");
		},
		setNativePopupURL(id: number, url: string) {
			return api.trusted() && api.popup()?.(id, toCString(url)) === true;
		},
		installIsolatedPreload(id: number, source: string) {
			return api.trusted() && api.preload()?.(id, toCString(source)) === true;
		},
		setStatusBar(id: number, enabled: boolean) {
			return api.trusted() && api.statusBar()?.(id, enabled) === true;
		},
	};
}
