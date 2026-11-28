#include "menu_commands.h"
#include "menu_callbacks.h"
#include <cassert>
#include <memory>
#include <iostream>
#include <vector>

struct QueuedMenuCallback {
    electrobun::StatusItemHandler handler;
    uint32_t id;
    std::string action;
};
static std::vector<QueuedMenuCallback> queuedMenuCallbacks;
static std::vector<std::string> deliveredMenuCallbacks;
static void firstMenuHandler(uint32_t id, const char *action) {
    deliveredMenuCallbacks.push_back("first:" + std::to_string(id) + ":" + action);
}
static void secondMenuHandler(uint32_t id, const char *action) {
    deliveredMenuCallbacks.push_back("second:" + std::to_string(id) + ":" + action);
}
static void queueMenuCallback(electrobun::StatusItemHandler handler, uint32_t id, const char *action) {
    queuedMenuCallbacks.push_back({handler, id, action});
}

static void testMenuCallbackDelivery() {
    using namespace electrobun;
    configureMenuCallbackDispatcher(nullptr);
    dispatchMenuCallback(firstMenuHandler, 1, "synchronous");
    assert(deliveredMenuCallbacks == std::vector<std::string>{"first:1:synchronous"});
    deliveredMenuCallbacks.clear();

    configureMenuCallbackDispatcher(queueMenuCallback);
    // Menu generations retain the original function pointer, just as the
    // platform resources do while an older popup is still tracking.
    const auto oldPopupHandler = firstMenuHandler;
    const auto currentHandler = secondMenuHandler;
    {
        const std::string currentAction = "new command";
        dispatchMenuCallback(currentHandler, 22, currentAction.c_str());
        const std::string oldAction = "old popup command";
        dispatchMenuCallback(oldPopupHandler, 11, oldAction.c_str());
    }
    dispatchMenuCallback(nullptr, 33, "ignored");
    assert(deliveredMenuCallbacks.empty());
    assert(queuedMenuCallbacks.size() == 2);
    assert(queuedMenuCallbacks[0].handler == secondMenuHandler);
    assert(queuedMenuCallbacks[1].handler == firstMenuHandler);
    // Removing or changing the dispatcher cannot change already queued owners.
    configureMenuCallbackDispatcher(nullptr);
    for (const auto &callback : queuedMenuCallbacks) callback.handler(callback.id, callback.action.c_str());
    const std::vector<std::string> expected{
        "second:22:new command", "first:11:old popup command"
    };
    assert(deliveredMenuCallbacks == expected);
    queuedMenuCallbacks.clear();
    deliveredMenuCallbacks.clear();
    dispatchMenuCallback(secondMenuHandler, 44, nullptr);
    assert(deliveredMenuCallbacks == std::vector<std::string>{"second:44:"});
}

int main() {
    testMenuCallbackDelivery();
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
