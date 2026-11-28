#include "menu_commands.h"
#include <cassert>
#include <memory>
#include <iostream>

int main() {
    using electrobun::MenuCommands;
    auto openPopup = std::make_shared<MenuCommands>();
    const auto originalId = openPopup->allocate();
    openPopup->set(originalId, "original popup");

    // 96,000 allocations in each owner category exceed the old process-wide
    // 16-bit boundary. A live popup must keep its own actions during rebuilds.
    for (unsigned generation = 0; generation < 6000; ++generation) {
        MenuCommands tray, application, context;
        for (auto* owner : {&tray, &application, &context}) {
            for (unsigned item = 0; item < 16; ++item) {
                const auto id = owner->allocate();
                assert(id >= MenuCommands::firstId && id <= MenuCommands::lastId);
                const auto expected = std::to_string(generation) + ":" + std::to_string(item);
                owner->set(id, expected);
                assert(*owner->find(id) == expected);
            }
            assert(owner->size() == 16);
        }
        assert(*openPopup->find(originalId) == "original popup");
        assert(*tray.find(originalId) != *openPopup->find(originalId));
    }

    MenuCommands full;
    for (uint32_t expected = MenuCommands::firstId; expected <= MenuCommands::lastId; ++expected) {
        const auto id = full.allocate();
        assert(id == expected);
    }
    const auto size = full.size();
    assert(full.allocate() == 0);
    assert(full.allocate() == 0);
    assert(full.size() == size);
    assert(full.find(0) == nullptr);
    assert(full.find(0x10000 + MenuCommands::firstId) == nullptr);
    MenuCommands fresh;
    assert(fresh.allocate() == MenuCommands::firstId);
    std::cout << "PASS: 288000 owner-scoped menu allocations, retained popup isolation, 16-bit exhaustion\n";
}
