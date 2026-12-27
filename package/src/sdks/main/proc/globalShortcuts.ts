interface ShortcutBackend {
	install(dispatch: (accelerator: string) => void): object;
	register(accelerator: string): boolean;
	unregister(accelerator: string): boolean;
	unregisterAll(): void;
	isRegistered(accelerator: string): boolean;
}

export function createGlobalShortcuts(backend: ShortcutBackend | null) {
	const handlers = new Map<string, () => void>();
	// Installing the callback starts a polling thread on Linux and creates a
	// message window on Windows. Keep the callback rooted once installed,
	// even after unregisterAll, as native deliveries may still be queued.
	let callback: object | undefined;

	return {
		/** Register an accelerator such as "CommandOrControl+Shift+Space". */
		register: (accelerator: string, handler: () => void): boolean => {
			if (!backend || handlers.has(accelerator)) return false;
			callback ??= backend.install((key) => handlers.get(key)?.());
			if (!backend.register(accelerator)) return false;
			handlers.set(accelerator, handler);
			return true;
		},
		unregister: (accelerator: string): boolean => {
			if (!backend?.unregister(accelerator)) return false;
			handlers.delete(accelerator);
			return true;
		},
		unregisterAll: (): void => {
			backend?.unregisterAll();
			handlers.clear();
		},
		isRegistered: (accelerator: string): boolean =>
			backend?.isRegistered(accelerator) ?? false,
	};
}
