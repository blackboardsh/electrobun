#include "webview_html.h"
#include "asset_read.h"
#include <sstream>
#include <atomic>
#include <cassert>
#include <cstdlib>
#include <cstring>
#include <thread>

using electrobun::WebviewHTML;

static void ffiCopiesAndEmptyHTML() {
    WebviewHTML store;
    assert(!store.snapshot(1));
    assert(!store.copyForFFI(1));
    store.set(1, "");
    assert(store.snapshot(1) && store.snapshot(1)->empty());
    auto* empty = store.copyForFFI(1);
    assert(empty && empty[0] == '\0');
    std::free(empty);

    char source[] = "<p>\xe4\xbd\xa0\xe5\xa5\xbd</p>";
    store.set(1, source);
    const std::string original(source);
    source[0] = 'x';
    int owner;
    store.attach(1, &owner);
    auto* copy = store.copyForFFI(1);
    assert(copy && original == copy);
    copy[0] = 'x';
    assert(*store.snapshot(1) == original);
    store.set(1, nullptr);
    assert(!store.copyForFFI(1));
    assert(std::strcmp(copy, source) == 0);
    std::free(copy);
    store.set(1, "again");
    store.retire(1, &owner);
    assert(!store.snapshot(1));
}

static void delayedCloseAndReuse() {
    WebviewHTML store;
    int first, replacement;
    store.attach(42, &first);
    store.set(42, "old");
    store.set(43, "independent");
    auto reader = store.snapshot(42);
    assert(reader == store.snapshot(42)); // no document copy for a second request
    store.attach(42, &replacement);
    assert(!store.snapshot(42));
    store.set(42, "replacement");
    store.retire(42, &first);
    assert(*store.snapshot(42) == "replacement");
    store.attach(42, &replacement);
    assert(*store.snapshot(42) == "replacement");
    store.retire(42, &replacement);
    store.retire(42, &replacement);
    assert(!store.snapshot(42));
    assert(*reader == "old");
    assert(*store.snapshot(43) == "independent");
}

static void releaseAfterLastReader() {
    WebviewHTML store;
    const std::string document(64 * 1024, 'a');
    int owner;
    for (uint32_t id = 1; id <= 512; ++id) {
        store.attach(id, &owner);
        store.set(id, document.c_str());
        auto reader = store.snapshot(id);
        std::weak_ptr<const std::string> retained = reader;
        store.retire(id, &owner);
        assert(!store.snapshot(id));
        assert(*reader == document);
        reader.reset();
        assert(retained.expired());
    }
}

static void concurrentReaders() {
    WebviewHTML store;
    int owner;
    const std::string first(8192, 'a'), second(16384, 'b');
    store.attach(2, &owner);
    store.set(2, first.c_str());
    auto original = store.snapshot(2);
    std::atomic<bool> done{false};
    std::thread writer([&] {
        for (int i = 0; i < 2000; ++i) {
            store.set(2, (i % 2 ? first : second).c_str());
            if (i % 5 == 0) store.set(2, nullptr);
        }
        store.retire(2, &owner);
        done.store(true);
    });
    do {
        auto current = store.snapshot(2);
        assert(!current || *current == first || *current == second);
    } while (!done.load());
    writer.join();
    assert(*original == first);
    assert(!store.snapshot(2));
}

static void responseReads() {
    WebviewHTML store;
    electrobun::WebviewResponseBody body;
    int owner;
    store.attach(23, &owner);
    const std::string original(65537, 'x');
    store.set(23, original.c_str());
    std::weak_ptr<const std::string> held = store.snapshot(23);
    body.startHTML(store.snapshot(23));
    assert(body.size() == original.size());
    char buffer[1024];
    int count = -1;
    assert(!body.read(nullptr, 1, count) && count == 0);
    assert(!body.read(buffer, -1, count) && count == 0);
    assert(!body.read(buffer, 0, count) && count == 0);
    assert(body.read(buffer, 1, count) && count == 1);
    std::string result(buffer, count);
    store.set(23, "new");
    store.retire(23, &owner);
    assert(!held.expired());
    while (body.read(buffer, sizeof(buffer), count)) {
        assert(count > 0 && count <= static_cast<int>(sizeof(buffer)));
        result.append(buffer, count);
    }
    assert(result == original && count == 0);
    assert(!body.read(buffer, 1, count) && count == 0);

    // A file can contain NULs. Beginning the next response releases the old
    // snapshot and rewinds the read position.
    body.startFile().assign("a\0b", 3);
    assert(held.expired());
    assert(body.read(buffer, 10, count) && count == 3 && !std::memcmp(buffer, "a\0b", 3));
    store.set(23, "");
    body.startHTML(store.snapshot(23));
    assert(body.size() == 0 && !body.read(buffer, 1, count) && count == 0);
    body.startHTML(nullptr);
    assert(body.read(buffer, sizeof(buffer), count));
    assert(std::string(buffer, count) == "<html><body>No content set</body></html>");
}

// A non-seekable source that grows after its initial chunk, returns short
// bulk reads, then offers a transient EOF. Reading past EOF is a bug.
class ChangingAsset final : public std::streambuf {
public:
    bool fail = false;
    unsigned fills = 0;
    unsigned bulk = 0;

private:
    std::string chunk;
    int_type underflow() override {
        switch (++fills) {
        case 1: chunk.assign(8193, 'a'); break;
        case 2: chunk.assign("\0\xffz", 3); break;
        case 3:
            if (fail) throw std::ios_base::failure("asset read failed");
            return traits_type::eof();
        default: assert(false); return traits_type::eof();
        }
        setg(chunk.data(), chunk.data(), chunk.data() + chunk.size());
        return traits_type::to_int_type(*gptr());
    }

    std::streamsize xsgetn(char* dest, std::streamsize count) override {
        assert(count > 0 && count <= egptr() - gptr());
        if (++bulk == 1) return 0;
        return std::streambuf::xsgetn(dest, count < 127 ? count : 127);
    }
};

static void assetReads() {
    for (size_t length : {0, 1, 255, 8191, 8192, 8193, 65537}) {
        std::string expected(length, '\0');
        for (size_t i = 0; i < length; ++i) expected[i] = static_cast<char>(i);
        std::stringbuf input(expected);
        assert(electrobun::readAssetBytes(input) == expected);
    }

    ChangingAsset changing;
    assert(electrobun::readAssetBytes(changing) ==
           std::string(8193, 'a') + std::string("\0\xffz", 3));
    assert(changing.fills == 3 && changing.bulk > 1);

    ChangingAsset broken;
    broken.fail = true;
    std::string output = "previous";
    try {
        output = electrobun::readAssetBytes(broken);
        assert(false);
    } catch (const std::ios_base::failure&) {
        assert(output == "previous");
    }
}

int main() {
    assetReads();
    responseReads();
    ffiCopiesAndEmptyHTML();
    delayedCloseAndReuse();
    releaseAfterLastReader();
    concurrentReaders();
}
