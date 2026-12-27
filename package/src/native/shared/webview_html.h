#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

namespace electrobun {

// Private to one native wrapper. Keep the exported C entry points and their
// allocation contract in the platform adapters.
class
#ifndef _WIN32
    __attribute__((visibility("hidden")))
#endif
    WebviewHTML {
public:
    using Snapshot = std::shared_ptr<const std::string>;

    WebviewHTML();
    ~WebviewHTML();

    // The owner is an identity only. Native teardown can arrive after Core
    // released the ID, so a stale removal must not erase its replacement.
    void attach(uint32_t id, const void* owner);
    void retire(uint32_t id, const void* owner);

    // Null clears the document. Empty HTML is a valid document. Readers
    // retain immutable bytes, independent of replacement or view lifetime.
    void set(uint32_t id, const char* html);
    Snapshot snapshot(uint32_t id) const;
    char* copyForFFI(uint32_t id) const;

private:
    struct State;
    std::unique_ptr<State> state_;
};

// One CEF resource response. File loaders write into an owned buffer;
// inline documents instead retain a snapshot for the entire read sequence.
class
#ifndef _WIN32
    __attribute__((visibility("hidden")))
#endif
    WebviewResponseBody {
public:
    std::string& startFile();
    void startHTML(WebviewHTML::Snapshot html);
    std::size_t size() const;
    bool read(void* output, int capacity, int& count);

private:
    WebviewHTML::Snapshot html_;
    std::string file_;
    std::size_t offset_ = 0;
    const std::string& bytes() const;
};

} // namespace electrobun
