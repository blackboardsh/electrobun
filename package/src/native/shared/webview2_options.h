#pragma once

#include "chromium_flags.h"
#include <string_view>

namespace electrobun {

// WebView2 rejects environments with different arguments for a shared
// user-data folder. Choose CDP once, including when cookies open it first.
template<class Available>
inline int webView2DebugPort(const char* value, int cefPort, Available available) {
    int port = 0;
    return value && parseRemoteDebuggingPort(value, &port) &&
        port != cefPort && available(port) ? port : 0;
}

inline bool webView2PasswordAutosave(bool optedIn, std::string_view partition) {
    return optedIn && (partition.empty() || partition.starts_with("persist:"));
}

struct WebView2Options {
    bool passwordAutosave = false;
    int debugPort = 0;
    std::string debugPartition = "persist:default";
    bool disableOcclusion = false;
    std::set<std::string> switches;

    void readBackgroundFlags(const ChromiumFlagConfig& flags) {
        for (const auto& flag : flags.flags) {
            if (!flag.hasValue && (flag.name == "disable-background-timer-throttling" ||
                flag.name == "disable-renderer-backgrounding" ||
                flag.name == "disable-backgrounding-occluded-windows")) {
                switches.insert(flag.name);
            }
            if (flag.hasValue && flag.name == "disable-features") {
                std::istringstream list(flag.value);
                std::string feature;
                while (std::getline(list, feature, ',')) {
                    if (trimAsciiWhitespace(feature) == "CalculateNativeWinOcclusion")
                        disableOcclusion = true;
                }
            }
        }
    }

    std::wstring arguments(const std::wstring* network, std::string_view partition,
                           bool bundledCEF = false) const {
        // Network-managed profiles intentionally omit the default localhost
        // exception and default disabled features. Preserve even an empty policy.
        std::wstring result = network ? *network : L"";
        auto append = [&](const std::wstring& arg) {
            if (!result.empty()) result += L" ";
            result += arg;
        };
        std::wstring features = network ? L"" : L"msWebOOUI,msPdfOOUI,msSmartScreenProtection";
        if (disableOcclusion) {
            if (!features.empty()) features += L",";
            features += L"CalculateNativeWinOcclusion";
        }
        if (!features.empty()) append(L"--disable-features=" + features);
        if (!network) append(L"--allow-insecure-localhost");
        for (const auto& name : switches) append(L"--" + std::wstring(name.begin(), name.end()));
        if (debugPort && partition == debugPartition)
            append(L"--remote-debugging-port=" + std::to_wstring(debugPort));
        // EmbeddedBrowserWebView.dll and libcef.dll can otherwise register
        // the same Chrome_WidgetWin_* class with different window procedures.
        // This switch is consumed by the WebView2 client, not by Chromium.
        // https://github.com/MicrosoftEdge/WebView2Feedback/issues/5540
        if (bundledCEF) append(L"--edge-webview-unique-window-class");
        return result;
    }
};

} // namespace electrobun
