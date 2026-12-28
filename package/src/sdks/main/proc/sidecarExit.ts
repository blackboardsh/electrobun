// Keep ordinary SDK imports independent of the optional sidecar FFI table.
// Core owns process-wide teardown even if the exception interrupts release.
let terminate: ((code: number) => void) | undefined;

export function armSidecarExit(forceExit: (code: number) => void) {
	terminate = forceExit;
}

export function forceExitWithSidecars() {
	// This normally never returns. Let the original fatal handler finish
	// when the application has no sidecars or the Core call fails.
	try {
		terminate?.(1);
	} catch {
		// No additional exception from the uncaughtException handler.
	}
}
