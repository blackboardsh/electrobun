/** Cottontail exposes a Bun compatibility version, so check its identity first. */
export function assertLifecycleRuntime(
	expected: "bun" | "cottontail",
	expectedVersion?: string,
	versions: Record<string, string | undefined> = process.versions,
) {
	const mainProcess = typeof versions.cottontail === "string" ? "cottontail"
		: typeof versions.bun === "string" ? "bun" : "unknown";
	if (mainProcess !== expected) {
		throw new Error(`fixture expected ${expected}, running ${mainProcess}`);
	}
	const runtimeVersion = versions[mainProcess];
	if (expectedVersion !== undefined && runtimeVersion !== expectedVersion) {
		throw new Error(`fixture expected ${expected} ${expectedVersion}, running ${runtimeVersion}`);
	}
	return { mainProcess, runtimeVersion };
}
