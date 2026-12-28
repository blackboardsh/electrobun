// navigation_rules.h - Cross-platform navigation rules checking
// Handles URL navigation rules with glob pattern matching
// Used across Windows, macOS, and Linux
//
// This is a header-only implementation to avoid build complexity.

#ifndef ELECTROBUN_NAVIGATION_RULES_H
#define ELECTROBUN_NAVIGATION_RULES_H

#include <optional>
#include <string>
#include <string_view>
#include <vector>
#include "glob_match.h"

namespace electrobun {

// Preserve the legacy Windows and Linux serialized rule spelling, including
// JSON escapes. macOS decodes these with NSJSONSerialization instead.
// Validation belongs to Core and the SDK, before the wrapper receives rules.
inline void setSerializedNavigationRules(std::vector<std::string>& rules, const char* json) {
    rules.clear();
    if (!json) return;
    std::string_view input(json);
    auto pos = input.find('[');
    if (pos == std::string_view::npos) return;
    while ((pos = input.find('"', pos + 1)) != std::string_view::npos) {
        const auto start = ++pos;
        while (pos < input.size() && (input[pos] != '"' || input[pos - 1] == '\\')) ++pos;
        if (pos == input.size()) break;
        rules.emplace_back(input.substr(start, pos - start));
    }
}

// No match leaves the decision to an earlier rule. A leading ^ blocks.
inline std::optional<bool> navigationDecision(std::string_view rule, std::string_view url) {
    const bool block = !rule.empty() && rule.front() == '^';
    if (block) rule.remove_prefix(1);
    if (globMatch(rule, url)) return !block;
    return std::nullopt;
}

// Last match wins, so walk backwards and stop at the first hit.
inline bool checkNavigationRulesForUrl(const std::vector<std::string>& rules,
                                       std::string_view url,
                                       bool defaultAllow = true) {
    for (auto it = rules.rbegin(); it != rules.rend(); ++it) {
        if (auto decision = navigationDecision(*it, url)) return *decision;
    }
    return defaultAllow;
}

// Overload that takes a comma-separated rules string
inline bool checkNavigationRulesForUrl(const std::string& rulesString,
                                       const std::string& url,
                                       bool defaultAllow = true) {
    std::vector<std::string> rules;

    size_t start = 0;
    size_t end = rulesString.find(',');

    while (end != std::string::npos) {
        std::string rule = rulesString.substr(start, end - start);
        // Trim whitespace
        size_t first = rule.find_first_not_of(" \t");
        size_t last = rule.find_last_not_of(" \t");
        if (first != std::string::npos) {
            rules.push_back(rule.substr(first, last - first + 1));
        }
        start = end + 1;
        end = rulesString.find(',', start);
    }

    // Add the last rule
    std::string rule = rulesString.substr(start);
    size_t first = rule.find_first_not_of(" \t");
    size_t last = rule.find_last_not_of(" \t");
    if (first != std::string::npos) {
        rules.push_back(rule.substr(first, last - first + 1));
    }

    return checkNavigationRulesForUrl(rules, url, defaultAllow);
}

} // namespace electrobun

#endif // ELECTROBUN_NAVIGATION_RULES_H
