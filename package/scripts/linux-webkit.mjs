// The CEF wrapper still offers GTK session and embedding APIs. Derive the
// optional API from the GTK object built with these exact headers and flags,
// including hidden references from GObject casts. No hand-maintained ABI list.
// nm -u -P emits one "name U" line per import on the Linux build hosts.
/** @param {string} imports */
export function webKitImports(imports) {
	return [...new Set(imports.split("\n")
		.map(line => line.split(/\s+/)[0])
		.filter(name => /^(?:(?:webkit|jsc)_|JS[A-Z])[a-zA-Z0-9_]+$/.test(name)))].sort();
}

/** @param {string} imports */
export function optionalWebKitHeader(imports) {
	// Notifications use the CEF JSON parser in this variant, so no
	// JavaScriptCore C API (JS*) calls should survive the second compile.
	const names = webKitImports(imports).filter(name => !name.startsWith("JS"));
	if (!names.includes("webkit_web_context_get_default") || !names.includes("jsc_value_to_string")) {
		throw new Error("Could not identify WebKitGTK and JavaScriptCore imports");
	}
	const fields = names.map(name => `    decltype(&::${name}) p_${name} = nullptr;`);
	const loads = names.map(name =>
		`        p_${name} = reinterpret_cast<decltype(p_${name})>(dlsym(handle, "${name}"));
        if (!p_${name}) return;`);
	const aliases = names.map(name => `#define ${name} (*optionalWebKit().p_${name})`);
	return `#pragma once
#include <dlfcn.h>
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
namespace {
struct OptionalWebKit {
    bool ready = false;
${fields.join("\n")}
    OptionalWebKit() {
        // WebKit depends on JavaScriptCore. dlsym on this handle searches
        // its dependencies too. GTK types can outlive their last view.
        void* handle = dlopen("libwebkit2gtk-4.1.so.0", RTLD_NOW | RTLD_LOCAL);
        if (!handle) return;
${loads.join("\n")}
        ready = true;
    }
};
const OptionalWebKit& optionalWebKit() {
    static const OptionalWebKit api;
    return api;
}
bool webKitAvailable() { return optionalWebKit().ready; }
}
G_GNUC_END_IGNORE_DEPRECATIONS
${aliases.join("\n")}
`;
}
