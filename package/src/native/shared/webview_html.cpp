#include "webview_html.h"
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>

namespace electrobun {

struct WebviewHTML::State {
    struct Entry {
        const void* owner = nullptr;
        Snapshot document;
    };
    std::mutex mutex;
    std::map<uint32_t, Entry> entries;
};

WebviewHTML::WebviewHTML() : state_(std::make_unique<State>()) {}
WebviewHTML::~WebviewHTML() = default;

void WebviewHTML::attach(uint32_t id, const void* owner) {
    std::lock_guard<std::mutex> lock(state_->mutex);
    auto& entry = state_->entries[id];
    // Preserve HTML supplied before the first registration.
    if (entry.owner && entry.owner != owner) entry.document.reset();
    entry.owner = owner;
}

void WebviewHTML::retire(uint32_t id, const void* owner) {
    std::lock_guard<std::mutex> lock(state_->mutex);
    const auto it = state_->entries.find(id);
    if (it != state_->entries.end() && it->second.owner == owner) state_->entries.erase(it);
}

void WebviewHTML::set(uint32_t id, const char* html) {
    // Allocate and release large strings outside the registry lock.
    Snapshot next;
    if (html) next = std::make_shared<const std::string>(html);
    std::lock_guard<std::mutex> lock(state_->mutex);
    if (html) {
        state_->entries[id].document.swap(next);
    } else {
        const auto it = state_->entries.find(id);
        if (it == state_->entries.end()) return;
        it->second.document.swap(next);
        if (!it->second.owner) state_->entries.erase(it);
    }
}

WebviewHTML::Snapshot WebviewHTML::snapshot(uint32_t id) const {
    std::lock_guard<std::mutex> lock(state_->mutex);
    const auto it = state_->entries.find(id);
    return it == state_->entries.end() ? nullptr : it->second.document;
}

char* WebviewHTML::copyForFFI(uint32_t id) const {
    const auto html = snapshot(id);
    if (!html) return nullptr;
    const size_t size = html->size() + 1;
    auto* copy = static_cast<char*>(std::malloc(size));
    if (copy) std::memcpy(copy, html->c_str(), size);
    return copy;
}

} // namespace electrobun
