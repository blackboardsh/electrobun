// cl /EHsc /std:c++20 /DNOMINMAX /utf-8 file_drag_test.cpp user32.lib shell32.lib ole32.lib
#include "file_drag.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>

using namespace electrobun::file_drag;
static std::vector<std::string> received;
static uint32_t accepted;
static double x, y;
static Target* replaceDuringDrop;
static uint32_t deliver(uint32_t id, uint64_t generation, double localX, double localY,
                        uint32_t offered, const char* path) {
    assert(id == 17 && generation == 0x100000001ull);
    assert(localX == x && localY == y);
    if (path) {
        received.emplace_back(path);
        if (replaceDuringDrop) replaceDuringDrop->replace(77, deliver);
    }
    return offered & accepted;
}

int main() {
    _set_error_mode(_OUT_TO_STDERR);
    auto hwnd = CreateWindowW(L"STATIC", L"", WS_POPUP, 10, 20, 320, 200, nullptr, nullptr, nullptr, nullptr);
    assert(hwnd);
    ComPtr<Target> slot;
    assert(attach(hwnd, slot, 17, 0x100000001ull, deliver) == 0);
    POINT origin{13, 19};
    assert(ClientToScreen(hwnd, &origin));
    POINTL pt{origin.x, origin.y};
    const auto dpi = electrobun::windowsDpiForWindow(hwnd);
    x = 13 * 96.0 / dpi;
    y = 19 * 96.0 / dpi;
    auto here = std::filesystem::current_path() / L"drag-test-data";
    assert(std::filesystem::create_directory(here));
    assert(!ownsGesture(hwnd));
    uint32_t action = 0;
    assert(start(hwnd, {}, 1, action) == 3 && !action);
    auto first = here / L"file drag 📘.txt";
    auto second = here / L"other" / L"test.txt";
    std::filesystem::create_directory(second.parent_path());
    for (auto& path : {first, second}) {
        auto file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, 0, nullptr);
        assert(file != INVALID_HANDLE_VALUE);
        CloseHandle(file);
    }
    {
        auto data = shellData({first.wstring(), second.wstring()});
        assert(data);
        accepted = 3;
        DWORD effect = DROPEFFECT_MOVE;
        assert(slot->DragEnter(data.Get(), 0, pt, &effect) == S_OK && !effect);
        effect = DROPEFFECT_COPY | DROPEFFECT_LINK;
        assert(slot->DragOver(0, pt, &effect) == S_OK && effect == DROPEFFECT_COPY);
        accepted = 2;
        effect = DROPEFFECT_COPY | DROPEFFECT_LINK;
        assert(slot->DragOver(0, pt, &effect) == S_OK && effect == DROPEFFECT_LINK);
        assert(received.empty());
        assert(slot->Drop(data.Get(), 0, pt, &effect) == S_OK && effect == DROPEFFECT_LINK);
        assert(received.size() == 2);
        assert(std::filesystem::u8path(received[0]) == first && std::filesystem::u8path(received[1]) == second);
        accepted = 0;
        effect = DROPEFFECT_COPY;
        assert(slot->DragEnter(data.Get(), 0, pt, &effect) == S_OK && !effect);
        assert(slot->DragLeave() == S_OK);
        effect = DROPEFFECT_COPY;
        assert(slot->Drop(data.Get(), 0, pt, &effect) == S_OK && !effect);
        assert(received.size() == 2);

        // A replacement from the first callback must not receive the
        // remainder of a previous registration's drop.
        replaceDuringDrop = slot.Get();
        accepted = 1;
        effect = DROPEFFECT_COPY;
        assert(slot->DragEnter(data.Get(), 0, pt, &effect) == S_OK && effect == DROPEFFECT_COPY);
        assert(slot->Drop(data.Get(), 0, pt, &effect) == S_OK && effect == DROPEFFECT_COPY);
        assert(received.size() == 3);
        replaceDuringDrop = nullptr;
    }
    auto stale = slot;
    detach(hwnd, slot);
    assert(!slot);
    assert(attach(hwnd, slot, 17, 0x100000001ull, deliver) == 0);
    auto data = shellData({first.wstring()});
    DWORD effect = DROPEFFECT_COPY;
    accepted = 1;
    assert(stale->DragEnter(data.Get(), 0, pt, &effect) == S_OK && !effect);
    data.Reset();
    stale.Reset();
    detach(hwnd, slot);
    DestroyWindow(hwnd);
    std::filesystem::remove(first);
    std::filesystem::remove(second);
    std::filesystem::remove(second.parent_path());
    std::filesystem::remove(here);
}
