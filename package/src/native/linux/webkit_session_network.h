#pragma once

#include "../shared/session_network.h"
#include <webkit2/webkit2.h>
#include <map>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>

namespace electrobun {

// Configuration can precede the UI loop. Keep settings independent of the
// lifetime of ephemeral WebKit contexts, and never touch the default manager.
class WebKitSessionNetwork {
    using Proxy = std::unique_ptr<WebKitNetworkProxySettings, decltype(&webkit_network_proxy_settings_free)>;
    std::mutex mutex;
    // Null entries mark previously used, unconfigured names.
    std::map<std::string, Proxy> profiles;
    size_t configured = 0;
    bool historyFull = false;

    static bool valid(std::string_view name) {
        if (name.substr(0, 8) == "persist:") name.remove_prefix(8);
        if (name.empty() || name.size() > 48 || name.front() < 'a' || name.front() > 'z' ||
            name == "default" || name == "private" || name == "system") return false;
        return name.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789-_") == name.npos;
    }

public:
    uint32_t install(const char* partition, const char* proxy,
                     const ElectrobunNetworkRule* rules, uint32_t count) {
        if (!partition || !valid(partition) || !proxy) return 5;
        // WebKitGTK UI-process resource signals cannot synchronously veto
        // or rewrite each network hop. Do not partially apply a mixed policy.
        if (count || rules) return 1;
        if (std::strncmp(proxy, "http://", 7) != 0) return 5;
        // Core validates the exact host and port grammar. Disallow accidental
        // credential or path forwarding even for direct native callers.
        std::string_view authority(proxy + 7);
        const auto colon = authority.find(':');
        if (!colon || colon == authority.npos || colon + 1 == authority.size() ||
            authority.substr(0, colon).find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789.-") != authority.npos ||
            authority.find_first_not_of("0123456789", colon + 1) != authority.npos) return 5;
        unsigned port = 0;
        for (char digit : authority.substr(colon + 1)) {
            port = port * 10 + digit - '0';
            if (port > 65535) return 5;
        }
        if (!port) return 5;

        std::lock_guard<std::mutex> lock(mutex);
        if (historyFull || profiles.count(partition)) return 2;
        if (configured >= 32) return 4;
        Proxy settings(webkit_network_proxy_settings_new(proxy, nullptr), webkit_network_proxy_settings_free);
        if (!settings) return 4;
        profiles.emplace(partition, std::move(settings));
        ++configured;
        return 0;
    }

    // Called before publishing each new manager. CEF passes no manager and
    // must not use a name that requires a WebKit-only proxy.
    bool use(const std::string& partition, WebKitWebsiteDataManager* manager) {
        if (!valid(partition)) return true;
        std::lock_guard<std::mutex> lock(mutex);
        auto it = profiles.find(partition);
        if (it == profiles.end()) {
            // Match Core's 256 prior-use slots. Legacy views keep working
            // after saturation, but no new name can be certified unused.
            if (profiles.size() - configured >= 256) historyFull = true;
            // An unused proxy has no deleter. Recording CEF history
            // must not load the optional WebKit library.
            else profiles.emplace(partition, Proxy(nullptr, nullptr));
            return true;
        }
        if (!it->second) return true;
        if (!manager) return false;
        webkit_website_data_manager_set_network_proxy_settings(manager, WEBKIT_NETWORK_PROXY_MODE_CUSTOM,
                                                               it->second.get());
        return true;
    }
};

} // namespace electrobun
