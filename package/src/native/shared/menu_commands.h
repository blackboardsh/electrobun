#pragma once
#include <cstdint>
#include <map>
#include <string>

namespace electrobun {
// Command IDs belong to one menu tree, not the process. A replacement gets a
// fresh registry; an open popup retains its original registry until selection.
class MenuCommands {
public:
    static constexpr uint32_t firstId = 2024;
    static constexpr uint32_t lastId = 0xffff;

    uint16_t allocate() {
        if (nextId_ > lastId) return 0;
        const auto id = static_cast<uint16_t>(nextId_++);
        actions_.emplace(id, std::string{});
        return id;
    }
    void set(uint16_t id, const std::string& action) {
        const auto entry = actions_.find(id);
        if (entry != actions_.end()) entry->second = action;
    }
    const std::string* find(uint32_t id) const {
        if (id > lastId) return nullptr;
        const auto entry = actions_.find(static_cast<uint16_t>(id));
        return entry == actions_.end() ? nullptr : &entry->second;
    }
    size_t size() const { return actions_.size(); }

private:
    uint32_t nextId_ = firstId;
    std::map<uint16_t, std::string> actions_;
};
}
