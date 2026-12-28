// cl /std:c++20 /EHsc /utf-8 clipboard_test.cpp user32.lib
#define NOMINMAX
#undef NDEBUG
#include "clipboard.h"
#include <cassert>
#include <vector>

namespace clip = electrobun::clipboard;
using Samples = std::vector<std::string>;

static uint32_t capture(void* context, const uint8_t* bytes, uint32_t size) {
    static_cast<Samples*>(context)->emplace_back(reinterpret_cast<const char*>(bytes), size);
    return 0;
}

static void bounds() {
    const std::string html = "<b>é🦉</b>";
    const auto encoded = clip::encodeHtml(html);
    std::string_view fragment;
    assert(clip::decodeHtml(encoded, fragment) && fragment == html);
    assert(encoded.substr(std::stoul(encoded.substr(encoded.find("StartFragment:") + 14)), html.size()) == html);
    assert(!clip::decodeHtml(encoded.substr(0, encoded.size() - 1), fragment));
    const auto emptyHtml = clip::encodeHtml("");
    assert(clip::decodeHtml(emptyHtml, fragment) && fragment.empty());
    auto overlapsHeader = encoded;
    overlapsHeader.replace(overlapsHeader.find("StartHTML:") + 10, 10, "0000000001");
    assert(!clip::decodeHtml(overlapsHeader, fragment));
    for (auto name : {"StartHTML:", "EndHTML:", "StartFragment:", "EndFragment:"}) {
        std::string corrupt = encoded;
        corrupt.replace(corrupt.find(name) + strlen(name), 10, "9999999999");
        assert(!clip::decodeHtml(corrupt, fragment));
    }
    const std::wstring path = L"C:\\é.txt";
    Samples items;
    assert(clip::emitWide(path.data(), path.size(), false, &items, capture) == 4 && items.empty());
    assert(clip::emitWide(path.data(), path.size() + 1, true, &items, capture) == 4);
    std::wstring tooMany;
    for (int i = 0; i < 65; ++i) tooMany.append(path).push_back(0);
    items.clear();
    assert(clip::emitWide(tooMany.data(), tooMany.size() + 1, true, &items, capture) == 4);
    assert(items.size() == 64);
}

// A private desktop alone would share the user's clipboard. Require a new
// noninteractive window station and verify it before any clipboard access.
static HWND privateOwner() {
    const auto name = L"ElectrobunClipboardTest-" + std::to_wstring(GetCurrentProcessId()) +
                      L"-" + std::to_wstring(GetTickCount64());
    HWINSTA station = CreateWindowStationW(name.c_str(), 0, WINSTA_ALL_ACCESS, nullptr);
    if (!station || !SetProcessWindowStation(station)) return nullptr;
    wchar_t actual[256]{};
    USEROBJECTFLAGS flags{};
    if (!GetUserObjectInformationW(GetProcessWindowStation(), UOI_NAME, actual, sizeof(actual), nullptr) ||
        name != actual || !GetUserObjectInformationW(station, UOI_FLAGS, &flags, sizeof(flags), nullptr) ||
        (flags.dwFlags & WSF_VISIBLE)) return nullptr;
    HDESK desktop = CreateDesktopW(L"ClipboardTest", nullptr, nullptr, 0, GENERIC_ALL, nullptr);
    if (!desktop || !SetThreadDesktop(desktop)) return nullptr;
    return CreateWindowW(L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, nullptr, nullptr);
}

int main() {
    bounds();
    const auto owner = privateOwner();
    if (!owner) {
        std::fprintf(stderr, "Private clipboard unavailable (%lu)\n", GetLastError());
        return 1;
    }
    const uint8_t png[] = {
        137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,1,0,0,0,1,8,6,0,0,0,31,21,196,137,
        0,0,0,11,73,68,65,84,120,156,99,96,0,2,0,0,5,0,1,122,94,171,63,0,0,0,0,73,69,78,68,174,66,96,130
    };
    assert(!clip::pngLength(png, sizeof(png) - 1));
    const char* files[] = {"C:\\café.txt", "D:\\🦉.png"};
    const char* text = "café 🦉";
    const char* html = "<b>café 🦉</b>";
    assert(clip::write(owner, text, html, png, sizeof(png), files, 2) == 0);
    assert(clip::write(owner, nullptr, html, nullptr, 0, nullptr, 0) == 5);
    assert(clip::write(owner, text, html, png, clip::pngLimit + 1, nullptr, 0) == 5);
    assert(clip::write(owner, text, nullptr, nullptr, 0, files, 65) == 5);
    const char* invalid[] = {"\xff"};
    assert(clip::write(owner, text, html, png, sizeof(png), invalid, 1) == 5);
    const auto read = [owner](uint32_t format, Samples expected) {
        Samples samples;
        assert(clip::read(owner, format, &samples, capture) == 0);
        assert(samples == expected);
    };
    read(1, {text});
    read(2, {html});
    read(4, {std::string(reinterpret_cast<const char*>(png), sizeof(png))});
    read(8, {files[0], files[1]});
    unsigned calls = 0;
    assert(clip::read(owner, 8, &calls, [](void* ctx, const uint8_t*, uint32_t) {
        ++*static_cast<unsigned*>(ctx);
        return 2u;
    }) == 2 && calls == 1);
    assert(clip::write(owner, "", nullptr, nullptr, 0, nullptr, 0) == 0);
    read(1, {""});
    Samples absent;
    assert(clip::read(owner, 2, &absent, capture) == 1 && absent.empty());
    assert(clip::read(owner, 3, &absent, capture) == 5 && absent.empty());
    DestroyWindow(owner);
}
