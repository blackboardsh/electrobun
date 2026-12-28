#include "views_url.h"
#include "mime_types.h"
#include "navigation_rules.h"

#include <cassert>
#include <string>

using electrobun::ViewsUrlPathError;
using electrobun::normalizeViewsRelativePath;

static void expectPath(const std::string& url, const std::string& expected) {
    std::string actual;
    ViewsUrlPathError error = ViewsUrlPathError::invalid_utf8;
    assert(normalizeViewsRelativePath(url, actual, &error));
    assert(error == ViewsUrlPathError::none);
    assert(actual == expected);
}

static void expectError(const std::string& url, ViewsUrlPathError expected) {
    std::string actual = "stale";
    ViewsUrlPathError error = ViewsUrlPathError::none;
    assert(!normalizeViewsRelativePath(url, actual, &error));
    assert(actual.empty());
    assert(error == expected);
}

static void expectMime(const std::string& url, std::string_view expected) {
    std::string path;
    assert(normalizeViewsRelativePath(url, path));
    assert(electrobun::mimeTypeForPath(path) == expected);
}

static void testNavigationRules() {
    using electrobun::checkNavigationRulesForUrl;
    using electrobun::setSerializedNavigationRules;
    std::vector<std::string> rules;
    setSerializedNavigationRules(rules,
        R"(["^*", "views://example/*", "^views://example/private/*", "views://example/private/a,b"])");
    assert(!checkNavigationRulesForUrl(rules, "https://external.example/"));
    assert(checkNavigationRulesForUrl(rules, "views://EXAMPLE/index.html"));
    assert(!checkNavigationRulesForUrl(rules, "views://example/private/b"));
    assert(checkNavigationRulesForUrl(rules, "views://example/private/a,b"));

    // Replacing a rule list clears the previous policy. Keep the desktop
    // wrappers' existing handling of serialized backslashes and quotes.
    setSerializedNavigationRules(rules, R"(["^http://*", "views://\"quoted\""])");
    assert(rules.size() == 2);
    assert(rules[1] == R"(views://\"quoted\")");
    assert(checkNavigationRulesForUrl(rules, "https://unmatched/"));
    assert(!checkNavigationRulesForUrl(rules, "https://unmatched/", false));
    setSerializedNavigationRules(rules, R"(["^*", ""])");
    assert(checkNavigationRulesForUrl(rules, ""));
    assert(!checkNavigationRulesForUrl(rules, "views://index.html"));
    setSerializedNavigationRules(rules, "[]");
    assert(rules.empty());
    assert(checkNavigationRulesForUrl(rules, "views://index.html"));
    setSerializedNavigationRules(rules, R"(["^*"])");
    setSerializedNavigationRules(rules, nullptr);
    assert(rules.empty());
}

int main() {
    testNavigationRules();

    expectMime("views://", "text/html");
    expectMime("views://icons.js/logo.PNG?cache=file.js#view.html", "image/png");
    expectMime("appdata://data.json", "application/json");
    expectMime("views://data.js%3F%23.json", "application/json");
    expectMime("views://data.json%23old", "application/octet-stream");
    expectMime("views://view.jsx", "text/jsx");
    expectMime("views://widget.TsX", "text/tsx");
    expectMime("views://bundle.min.mjs", "text/javascript");
    expectMime("views://font.woff2", "font/woff2");
    expectMime("views://module%2Ewasm", "application/wasm");
    expectMime("views://folder.html/README", "application/octet-stream");
    expectMime("views://folder.js/unknown.", "application/octet-stream");
    expectMime("views://not.html.bak", "application/octet-stream");
    assert(electrobun::getMimeTypeFromUrl("icon.svg?file=app.js") == "image/svg+xml");
    assert(electrobun::getMimeTypeFromUrl("file.CSS#data.json") == "text/css");

    expectPath("views://", "index.html");
    expectPath("views:////nested//index.html/", "nested/index.html");
    expectPath("views://nested\\asset.js", "nested/asset.js");
    expectPath("views://folder/./asset.js", "folder/asset.js");
    expectPath(
        "views://folder/hello%20world%23%3F.txt?cache=1#section",
        "folder/hello world#?.txt"
    );
    expectPath("views://unicode/%E2%9C%93.txt", "unicode/\xe2\x9c\x93.txt");
    expectPath("appdata://fixture.txt", "fixture.txt");
    expectPath("appdata://folder/asset.png?cache=1", "folder/asset.png");

    expectError("views://bad%", ViewsUrlPathError::malformed_percent_encoding);
    expectError("views://bad%2", ViewsUrlPathError::malformed_percent_encoding);
    expectError("views://bad%GG", ViewsUrlPathError::malformed_percent_encoding);
    expectError("views://nested%2fsecret", ViewsUrlPathError::encoded_separator);
    expectError("views://nested%5Csecret", ViewsUrlPathError::encoded_separator);
    expectError("views://asset%00.js", ViewsUrlPathError::nul_byte);
    expectError("views://asset%0A.js", ViewsUrlPathError::control_character);
    expectError("views://../secret", ViewsUrlPathError::traversal);
    expectError("views://safe/%2e%2e/secret", ViewsUrlPathError::traversal);
    expectError("views://C:/secret", ViewsUrlPathError::drive_prefix);
    expectError("views://safe/d:/secret", ViewsUrlPathError::drive_prefix);
    expectError("views://bad/%C0%AF", ViewsUrlPathError::invalid_utf8);
    expectError("views://bad/%FF", ViewsUrlPathError::invalid_utf8);
    expectError("appdata://../secret", ViewsUrlPathError::traversal);
    expectError("appdata://safe/%2e%2e/secret", ViewsUrlPathError::traversal);
    return 0;
}
