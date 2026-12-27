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
    // Escaped UTF-16 and literal UTF-8 must address the same byte paths.
    // Literal backslashes must not start a second round of escape decoding.
    archive = open(R"({"f\u0069les":{"vi\u0065ws":{"files":{
        "index.html":{"size":3,"offset":"0","metadata":["\/","\u0000"]},
        "caf\u00E9-\u96ea-\uD83d\uDE80.js":{"size":3,"offset":"3"},
        "raw-雪.js":{"size":3,"offset":"0"},
        "\\u0061\"\b\f\n\r\t":{"size":3,"offset":"3"},
        "line\nbreak":{"size":3,"offset":"0"},
        "linenbreak":{"size":3,"offset":"3"}
    }}}})");
    assert(archive);
    read("views/index.html", binary);
    read("views/caf\xc3\xa9-\xe9\x9b\xaa-\xf0\x9f\x9a\x80.js", "xyz");
    read("views/raw-\xe9\x9b\xaa.js", binary);
    read("views/\\u0061\"\b\f\n\r\t", "xyz");
    read("views/line\nbreak", binary);
    read("views/linenbreak", "xyz");
    archive.reset();

    constexpr char nulName[] = "{\"files\":{\"a\0b\":{\"files\":{}}}}";
    assert(!open(std::string_view(nulName, sizeof(nulName) - 1)));
    for (auto malformed : {
        R"({"files":{"a\q":{"files":{}}}})",
        R"({"files":{"a\u00xz":{"files":{}}}})",
        R"({"files":{"a\u123":{"files":{}}}})",
        R"({"files":{"a\uD800":{"files":{}}}})",
        R"({"files":{"a\uD800\u0061":{"files":{}}}})",
        R"({"files":{"a\uDC00":{"files":{}}}})",
        R"({"files":{"a\u0000b":{"files":{}}}})",
        R"({"files":{"a":{"files":{}},"\u0061":{"files":{}}}})",
        R"({"files":{},"metadata":"\x41"})",
        R"({"files":{"a\u12)",
        R"({"files":{"a\)",
        "{\"files\":{\"a\nb\":{\"files\":{}}}}",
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
