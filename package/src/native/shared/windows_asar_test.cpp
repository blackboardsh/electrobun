#include "windows_asar.h"
#include <cassert>
#include <cstring>
#include <thread>
#ifdef _WIN32
#include "windows_asset_stream.h"
#endif

void runWindowsAsarTests(const std::filesystem::path& directory) {
    using electrobun::WindowsAsarArchive;
    const auto path = directory / "test.asar";
    const std::string payload("A\0Bxyz", 6);
    const auto open = [&](std::string_view json) {
        std::ofstream out(path, std::ios::binary);
        const uint64_t length = json.size();
        out.write(reinterpret_cast<const char*>(&length), 8);
        out << json << std::string((4 - length % 4) % 4, '\0') << payload;
        out.close();
        assert(out);
        return WindowsAsarArchive::open(path);
    };

    auto archive = open(R"({"files":{"views":{"files":{
        "a}.js":{"size":3,"offset":"0","metadata":{"nested":["files","}"]}},
        "files":{"offset":"3", "size":3},
        "empty":{"size":0,"offset":"6"}
    }}}})");
    assert(archive);
    const auto read = [&](std::string_view name, std::string_view expected) {
        char bytes[3]{};
        bool allocated = false;
        assert(archive->readFile(name, [&](size_t n) {
            assert(!allocated && n == sizeof(bytes));
            allocated = true;
            return bytes;
        }));
        assert(allocated && std::string_view(bytes, sizeof(bytes)) == expected);
    };
    const std::string_view binary(payload.data(), 3);
    for (auto missing : {"missing", "views", "views/empty", "views/files/child"}) {
        assert(!archive->readFile(missing, [](size_t) -> char* { assert(false); return nullptr; }));
    }
    assert(!archive->readFile("views/files", [](size_t) -> char* { return nullptr; }));
    std::thread other([&] {
        for (int i = 0; i < 100; ++i) read("/views//files", "xyz");
    });
    for (int i = 0; i < 100; ++i) read("views/a}.js", binary);
    other.join();

#ifdef _WIN32
    using electrobun::WindowsAssetStream;
    const auto check = [&](IStream* stream) {
        assert(stream);
        char bytes[8]{};
        ULONG count = 0;
        assert(SUCCEEDED(stream->Read(bytes, sizeof(bytes), &count)));
        assert(count == 3 && std::memcmp(bytes, payload.data(), count) == 0);
        stream->Release();
    };
    WindowsAssetStream buffer;
    assert(archive->readFile("views/a}.js", [&](size_t n) { return buffer.allocate(n); }));
    check(buffer.detach());
    check(WindowsAssetStream::copy(binary));
    assert(!WindowsAssetStream::copy({}));
#endif
    archive.reset();
    for (auto malformed : {
        R"({"files":{"x":{"size":1}}})",
        R"({"files":{"x":{"size":-1,"offset":"0"}}})",
        R"({"files":{"x":{"size":1,"offset":"18446744073709551616"}}})",
        R"({"files":{"x":{"size":18446744073709551615,"offset":"1"}}})",
        R"({"files":{"x":{"size":2,"offset":"5"}}})",
        R"({"files":{"x":{"size":1,"offset":"0x"}}})",
        R"({"files":{"x":{"size":1,"offset":"0"}})",
        R"({"files":{"x":{"unknown":true}}})"
    }) assert(!open(malformed));
    std::string nested;
    for (int i = 0; i < 300; ++i) nested += R"({"files":{"d":)";
    nested += R"({"files":{}})";
    for (int i = 0; i < 300; ++i) nested += "}}";
    assert(!open(nested));
    assert(open(R"({"files":{}})"));
    std::filesystem::remove(path);
}
