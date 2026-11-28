// Data references live as long as their owning menu generation. Native command
// IDs may be reused, but these tokens never alias a previously serialized item.
const registry = new Map<string, unknown>();
let nextId = 0;
const delimiter = "|EB|";

export function createMenuActionScope() {
	const ids = new Set<string>();
	return {
		serialize(action: string, data: unknown): string {
			// Most menu items carry no data; they need no retained registry entry.
			if (data === undefined) return `${delimiter}|${action}`;
			const id = `menuData_${++nextId}`;
			registry.set(id, data);
			ids.add(id);
			return `${delimiter}${id}|${action}`;
		},
		dispose() {
			for (const id of ids) registry.delete(id);
			ids.clear();
		},
	};
}

export function deserializeMenuAction(encoded: string): { action: string; data: unknown; stale?: boolean } {
	if (!encoded.startsWith(delimiter)) return { action: encoded, data: undefined };
	const separator = encoded.indexOf("|", delimiter.length);
	if (separator < 0) return { action: encoded, data: undefined };
	const id = encoded.slice(delimiter.length, separator);
	return {
		action: encoded.slice(separator + 1),
		data: id ? registry.get(id) : undefined,
		...(id && !registry.has(id) ? { stale: true } : {}),
	};
}

// Internal diagnostic used by regression tests; not a public SDK export.
export const retainedMenuDataCount = () => registry.size;
