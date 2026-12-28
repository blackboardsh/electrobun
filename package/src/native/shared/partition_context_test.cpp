#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <string>
#include <utility>
#include <vector>

template <typename T>
using CefRefPtr = T*;

struct CefSchemeHandlerFactory {};

struct CefRequestContextSettings {
    bool persist_session_cookies = false;
    std::string cache_path;
};

class CefString {
public:
    explicit CefString(std::string* value) : value_(value) {}

    void FromString(const std::string& value) {
        *value_ = value;
    }

private:
    std::string* value_;
};

class CefRequestContext {
public:
    explicit CefRequestContext(bool global, CefRequestContextSettings settings = {})
        : global(global), settings(std::move(settings)) {}

    static CefRefPtr<CefRequestContext> CreateContext(
        const CefRequestContextSettings& settings,
        void*) {
        if (failNextCreate()) {
            failNextCreate() = false;
            return nullptr;
        }
        createdContexts().push_back(std::make_unique<CefRequestContext>(false, settings));
        return createdContexts().back().get();
    }

    static CefRefPtr<CefRequestContext> GetGlobalContext() {
        return &globalContext();
    }

    void RegisterSchemeHandlerFactory(
        const std::string& scheme,
        const std::string& domain,
        CefRefPtr<CefSchemeHandlerFactory> factory) {
        registeredSchemes.push_back({scheme, domain, factory});
    }

    struct RegisteredScheme {
        std::string scheme;
        std::string domain;
        CefRefPtr<CefSchemeHandlerFactory> factory;
    };

    static std::vector<std::unique_ptr<CefRequestContext>>& createdContexts() {
        static std::vector<std::unique_ptr<CefRequestContext>> contexts;
        return contexts;
    }

    static CefRequestContext& globalContext() {
        static CefRequestContext context(true);
        return context;
    }

    static bool& failNextCreate() {
        static bool fail = false;
        return fail;
    }

    bool global;
    CefRequestContextSettings settings;
    std::vector<RegisteredScheme> registeredSchemes;
};

#include "partition_context.h"

namespace {

std::vector<std::string> builtPartitionPaths;

[[noreturn]] void fail(const std::string& message) {
    std::cerr << "partition_context_test: " << message << '\n';
    std::exit(1);
}

void expect(bool condition, const std::string& message) {
    if (!condition) fail(message);
}

void expectSchemes(const CefRequestContext* context, const CefSchemeHandlerFactory* factory,
                   const std::string& partition) {
    expect(context != nullptr, partition + " must create a request context");
    const auto& registrations = context->registeredSchemes;
    expect(registrations.size() == 2, partition + " must register exactly two schemes");
    bool views = false, appdata = false;
    for (const auto& entry : registrations) {
        expect(entry.domain.empty(), partition + " must register " + entry.scheme + " for all domains");
        expect(entry.factory == factory, partition + " must use the supplied factory for " + entry.scheme);
        if (entry.scheme == "views") views = true;
        if (entry.scheme == "appdata") appdata = true;
    }
    expect(views && appdata, partition + " must register both views and appdata");
}

void resetState() {
    CefRequestContext::createdContexts().clear();
    CefRequestContext::failNextCreate() = false;
    CefRequestContext::globalContext().registeredSchemes.clear();
    electrobun::partitionContextMap_().clear();
    builtPartitionPaths.clear();
}

} // namespace

namespace electrobun {

std::string buildAndEnsurePartitionCachePath(const std::string& partitionName) {
    builtPartitionPaths.push_back(partitionName);
    return "/profiles/" + partitionName;
}

} // namespace electrobun

int main() {
    CefSchemeHandlerFactory schemeFactory;

    resetState();
    auto* persistentDefault = electrobun::getOrCreateRequestContextForPartition(
        "persist:default", 1, &schemeFactory);
    expect(persistentDefault == CefRequestContext::GetGlobalContext(),
           "persist:default must select CEF's global request context");
    expect(CefRequestContext::createdContexts().empty(),
           "persist:default must not create a custom request context");
    expect(builtPartitionPaths.empty(),
           "persist:default must not create a named partition profile");
    expectSchemes(persistentDefault, &schemeFactory, "persist:default");

    resetState();
    auto* namedPersistentFirst = electrobun::getOrCreateRequestContextForPartition(
        "persist:account-a", 2, &schemeFactory);
    expectSchemes(namedPersistentFirst, &schemeFactory, "persist:account-a");
    auto* namedPersistentSecond = electrobun::getOrCreateRequestContextForPartition(
        "persist:account-a", 3, &schemeFactory);
    expect(namedPersistentFirst != CefRequestContext::GetGlobalContext(),
           "a named persistent partition must remain isolated from the global profile");
    expect(namedPersistentFirst == namedPersistentSecond,
           "a named persistent partition must reuse its cached request context");
    expect(CefRequestContext::createdContexts().size() == 1,
           "a named persistent partition must create exactly one request context");
    expect(builtPartitionPaths == std::vector<std::string>{"account-a"},
           "a named persistent partition must build its own profile path");
    expect(namedPersistentFirst->settings.persist_session_cookies,
           "a named persistent partition must persist session cookies");
    expect(namedPersistentFirst->settings.cache_path == "/profiles/account-a",
           "a named persistent partition must use its isolated profile path");

    resetState();
    CefRequestContext::failNextCreate() = true;
    auto* failedPersistent = electrobun::getOrCreateRequestContextForPartition(
        "persist:retryable", 4, &schemeFactory);
    expect(failedPersistent == nullptr,
           "a failed named context creation must report failure");
    expect(electrobun::partitionContextMap_().find("persist:retryable") ==
               electrobun::partitionContextMap_().end(),
           "a failed named context must not poison the persistent cache");

    auto* retriedPersistent = electrobun::getOrCreateRequestContextForPartition(
        "persist:retryable", 5, &schemeFactory);
    expect(retriedPersistent != nullptr,
           "a named context creation failure must be retryable");
    expectSchemes(retriedPersistent, &schemeFactory, "persist:retryable");
    expect(builtPartitionPaths ==
               std::vector<std::string>{"retryable", "retryable"},
           "a retry must rebuild the named profile path");

    resetState();
    auto* ephemeralFirst = electrobun::getOrCreateRequestContextForPartition(
        "temporary", 6, &schemeFactory);
    auto* ephemeralSecond = electrobun::getOrCreateRequestContextForPartition(
        "temporary", 7, &schemeFactory);
    expectSchemes(ephemeralFirst, &schemeFactory, "first temporary partition");
    expectSchemes(ephemeralSecond, &schemeFactory, "second temporary partition");
    expect(ephemeralFirst != ephemeralSecond,
           "a named ephemeral partition must create a fresh context per webview");
    expect(!ephemeralFirst->global && !ephemeralSecond->global,
           "a named ephemeral partition must not use the global profile");
    expect(!ephemeralFirst->settings.persist_session_cookies &&
               !ephemeralSecond->settings.persist_session_cookies,
           "a named ephemeral partition must remain in memory");
    expect(builtPartitionPaths.empty(),
           "a named ephemeral partition must not build a disk profile path");

    resetState();
    auto* unnamedFirst = electrobun::getOrCreateRequestContextForPartition(
        nullptr, 8, &schemeFactory);
    auto* unnamedSecond = electrobun::getOrCreateRequestContextForPartition(
        "", 9, &schemeFactory);
    expectSchemes(unnamedFirst, &schemeFactory, "omitted partition");
    expectSchemes(unnamedSecond, &schemeFactory, "empty partition");
    expect(unnamedFirst != unnamedSecond,
           "an omitted partition must retain fresh ephemeral context semantics");
    expect(!unnamedFirst->global && !unnamedSecond->global,
           "an omitted partition must not be conflated with persist:default");

    std::cout << "partition_context_test: passed\n";
    return 0;
}
