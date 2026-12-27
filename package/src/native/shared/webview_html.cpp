#include "webview_html.h"
#include <algorithm>
#include <cstdlib>
#include <utility>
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

std::string& WebviewResponseBody::startFile() {
    html_.reset();
    offset_ = 0;
    file_.clear();
    return file_;
}

void WebviewResponseBody::startHTML(WebviewHTML::Snapshot html) {
    offset_ = 0;
    std::string().swap(file_);
    html_ = std::move(html);
    if (!html_) file_ = "<html><body>No content set</body></html>";
}

const std::string& WebviewResponseBody::bytes() const {
    return html_ ? *html_ : file_;
}

size_t WebviewResponseBody::size() const { return bytes().size(); }

bool WebviewResponseBody::read(void* output, int capacity, int& count) {
    count = 0;
    const auto& body = bytes();
    if (!output || capacity <= 0 || offset_ >= body.size()) return false;
    // Clamp before narrowing. Large documents can exceed INT_MAX even
    // though the CEF read buffer accepts only an int byte count.
    const auto n = std::min(body.size() - offset_, static_cast<size_t>(capacity));
    std::memcpy(output, body.data() + offset_, n);
    offset_ += n;
    count = static_cast<int>(n);
    return true;
}

} // namespace electrobun
