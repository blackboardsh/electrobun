// Customize the hosted application here, and its package identity in
// electrobun.config.ts. Add only the origins required by your sign-in flow.
export const hostedApp = {
	title: "Hosted App",
	url: "https://example.com/",
	partition: "persist:hosted-app",
	additionalOrigins: [] as string[],
};

export function navigationRulesFor(homeUrl: string, additionalOrigins: string[] = []): string[] {
	const origins = [homeUrl, ...additionalOrigins].map((input) => {
		const url = new URL(input);
		if (
			!["https:", "http:"].includes(url.protocol) ||
			url.username || url.password ||
			/[*?{}\\]/.test(url.hostname)
		) {
			throw new Error("Hosted app URLs must use HTTP(S), without credentials or wildcard hosts.");
		}
		return `${url.origin}/*`;
	});
	// Rules are evaluated in order: deny everything, then allow explicit origins.
	return ["^*", ...new Set(origins)];
}
