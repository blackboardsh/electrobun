#pragma once

#include <charconv>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>

namespace electrobun {

// zig-asar: u64 LE JSON length, JSON, padding to 4 bytes, file data.
// The launcher can call this before COM is initialized or libasar.dll is
// available. Parse each member once, retaining only names and file ranges.
class WindowsAsarArchive {
    struct Entry {
        using Files = std::map<std::string, Entry, std::less<>>;
        std::unique_ptr<Files> files;
        uint64_t offset = 0;
        uint64_t size = 0;
    };
    Entry root;
    std::ifstream file;
    std::mutex readMutex;
    uint64_t dataOffset = 0;

    struct Header {
        std::string_view rest;
        uint64_t payloadSize;
        static constexpr unsigned maxDepth = 256;

        void space() {
            while (!rest.empty() && (rest.front() == ' ' || rest.front() == '\t' ||
                   rest.front() == '\n' || rest.front() == '\r')) rest.remove_prefix(1);
        }

        bool take(char c) {
            space();
            if (rest.empty() || rest.front() != c) return false;
            rest.remove_prefix(1);
            return true;
        }

        bool string(std::string* out = nullptr) {
            if (!take('"')) return false;
            while (!rest.empty()) {
                char c = rest.front();
                rest.remove_prefix(1);
                if (c == '"') return true;
                if (c == '\\') {
                    if (rest.empty()) return false;
                    c = rest.front();
                    rest.remove_prefix(1);
                }
                if (out) out->push_back(c);
            }
            return false;
        }

        bool number(uint64_t& out) {
            space();
            if (rest.empty()) return false;
            const auto result = std::from_chars(rest.data(), rest.data() + rest.size(), out);
            if (result.ec != std::errc{}) return false;
            rest.remove_prefix(static_cast<size_t>(result.ptr - rest.data()));
            return true;
        }

        // Ignore optional metadata without treating its keys as file entries.
        bool skipValue(unsigned depth) {
            space();
            if (rest.empty() || depth > maxDepth) return false;
            if (rest.front() == '"') return string();
            if (rest.front() == '{' || rest.front() == '[') {
                const bool object = rest.front() == '{';
                rest.remove_prefix(1);
                const char end = object ? '}' : ']';
                if (take(end)) return true;
                do {
                    if (object && (!string() || !take(':'))) return false;
                    if (!skipValue(depth + 1)) return false;
                } while (take(','));
                return take(end);
            }
            const auto n = rest.find_first_of(" \t\r\n,}]");
            if (!n || n == std::string_view::npos) return false;
            rest.remove_prefix(n);
            return true;
        }

        bool entry(Entry& out, unsigned depth) {
            if (depth > maxDepth || !take('{')) return false;
            bool size = false, offset = false;
            do {
                std::string key;
                if (!string(&key) || !take(':')) return false;
                if (key == "files") {
                    if (out.files || !take('{')) return false;
                    out.files = std::make_unique<Entry::Files>();
                    if (!take('}')) {
                        do {
                            std::string name;
                            if (!string(&name) || !take(':')) return false;
                            auto [it, inserted] = out.files->try_emplace(std::move(name));
                            if (!inserted || !entry(it->second, depth + 1)) return false;
                        } while (take(','));
                        if (!take('}')) return false;
                    }
                } else if (key == "size") {
                    if (size || !number(out.size)) return false;
                    size = true;
                } else if (key == "offset") {
                    if (offset || !take('"') || !number(out.offset) || !take('"')) return false;
                    offset = true;
                } else if (!skipValue(depth + 1)) return false;
            } while (take(','));
            if (!take('}')) return false;
            if (out.files) return !size && !offset;
            return depth && size && offset && out.offset <= payloadSize &&
                   out.size <= payloadSize - out.offset;
        }
    };

    const Entry* find(std::string_view path) const {
        const Entry* node = &root;
        while (!path.empty()) {
            const auto slash = path.find('/');
            const auto part = path.substr(0, slash);
            if (!part.empty()) {
                if (!node->files) return nullptr;
                const auto it = node->files->find(part);
                if (it == node->files->end()) return nullptr;
                node = &it->second;
            }
            if (slash == std::string_view::npos) break;
            path.remove_prefix(slash + 1);
        }
        return node;
    }

public:
    static std::unique_ptr<WindowsAsarArchive> open(const std::filesystem::path& path) noexcept {
        try {
            auto archive = std::make_unique<WindowsAsarArchive>();
            auto& file = archive->file;
            file.open(path, std::ios::binary | std::ios::ate);
            const std::streamoff end = file.tellg();
            if (end < 8) return nullptr;
            file.seekg(0);
            uint64_t length = 0;
            if (!file.read(reinterpret_cast<char*>(&length), 8) || !length || length > 100 * 1024 * 1024)
                return nullptr;
            archive->dataOffset = (8 + length + 3) & ~uint64_t{3};
            if (archive->dataOffset > static_cast<uint64_t>(end)) return nullptr;
            std::string json(static_cast<size_t>(length), '\0');
            if (!file.read(json.data(), static_cast<std::streamsize>(length))) return nullptr;
            Header header{json, static_cast<uint64_t>(end) - archive->dataOffset};
            if (!header.entry(archive->root, 0)) return nullptr;
            header.space();
            if (!header.rest.empty()) return nullptr;
            return archive;
        } catch (...) {
            return nullptr;
        }
    }

    // Preserve the launcher's empty/missing convention. The caller owns the
    // destination even after a short read. Only the file cursor is shared.
    template<class Allocate>
    bool readFile(std::string_view path, Allocate allocate) noexcept {
        try {
            const auto* entry = find(path);
            if (!entry || !entry->size || entry->size > (std::numeric_limits<size_t>::max)() ||
                entry->size > (std::numeric_limits<std::streamsize>::max)()) return false;
            char* bytes = allocate(static_cast<size_t>(entry->size));
            if (!bytes) return false;
            std::lock_guard<std::mutex> lock(readMutex);
            file.clear();
            file.seekg(static_cast<std::streamoff>(dataOffset + entry->offset));
            return bool(file.read(bytes, static_cast<std::streamsize>(entry->size)));
        } catch (...) {
            return false;
        }
    }
};

} // namespace electrobun
