#pragma once

#include <atomic>
#include <string>
#include <string_view>

// Shared by the real WebView2 and CEF DLL harnesses. This is intentionally
// independent of legacy events (the CEF fixture installs no legacy handler).
namespace navigationTest {
using Handler = void (*)(uint32_t, uint32_t, const char*, int32_t, const char*);
inline std::atomic<int> sequence{0};
inline std::atomic<int> blocked{0};
inline std::atomic<int> failures{0};
inline std::atomic<bool> recovered{false};
inline std::atomic<bool> unexpected{false};
inline constexpr char recovery[] = "about:blank?recovery";
inline constexpr char target[] = "about:blank?navigation";
inline constexpr char forbidden[] = "file:///C:/electrobun-missing-089f5422/forbidden.html";
inline constexpr char missing[] = "file:///C:/electrobun-missing-089f5422/index.html";
inline void receive(uint32_t id, uint32_t phase, const char* url, int32_t, const char* reason) {
    if (id != 41 || !url) return;
    std::string_view value(url);
    if (value == target) {
        int current = sequence.load();
        if ((current == 0 && phase == 1) || (current == 1 && phase == 3) || (current == 2 && phase == 4)) {
            ++sequence;
        } else {
            unexpected = true;
        }
    } else if (value == forbidden) {
        if (phase == 6 && reason && std::string_view(reason) == "policy") ++blocked;
        else unexpected = true;
    } else if (value == recovery) {
        if (phase == 4) recovered = true;
    } else if (value == missing) {
        // WebView2 reports UNKNOWN (0) for the missing file, CEF reports -6.
        if (phase == 5 && reason && std::string_view(reason) == "network") ++failures;
        else if (phase != 1) unexpected = true;
    }
}

inline void check(HMODULE module, void* view) {
    auto rules = symbol<void(*)(void*, const char*)>(module, "setWebviewNavigationRules");
    auto navigate = symbol<void(*)(void*, const char*)>(module, "loadURLInWebView");
    auto subscribe = symbol<void(*)(Handler)>(module, "setWebviewLifecycleHandler");
    until([] { return sequence == 3 || unexpected; }, "Missing native navigation events");
    require(!unexpected, "Expected one start, commit and finish");
    const std::string deny = std::string(R"(["^)") + forbidden + R"("])";
    rules(view, deny.c_str());
    navigate(view, forbidden);
    until([] { return blocked || unexpected; }, "Missing native policy block");
    require(!unexpected, "Expected policy block without a start");
    navigate(view, missing);
    until([] { return failures || unexpected; }, "Missing native navigation failure");
    // Let any subsequent OnLoadEnd for the failed document run before
    // checking the terminal event count. Both engines must recover.
    navigate(view, recovery);
    until([] { return recovered || unexpected; }, "No successful navigation after failure");
    require(failures == 1 && blocked == 1 && !unexpected, "Duplicate terminal event or incorrect error");
    subscribe(nullptr);
    std::puts("PASS: main document lifecycle, policy block and offline file failure");
}
} // namespace navigationTest
