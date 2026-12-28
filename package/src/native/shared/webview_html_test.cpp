#include "webview_html.h"
#include "asset_read.h"
#include "cef_asset_access.h"
#include "webview_init.h"
#include "webview_output.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cstdlib>
#include <cstring>
#include <sstream>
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

static void assetAccess() {
    using electrobun::CefAssetOwner;
    using electrobun::CefAssetResponse;
    using electrobun::WebviewResponseBody;
    electrobun::CefAssetRegistry browsers;
    WebviewHTML documents;
    int loads = 0;
    auto load = [&](uint32_t id, bool appData, WebviewResponseBody& body) {
        ++loads;
        if (appData) body.startFile() = "user data";
        else body.startHTML(documents.snapshot(id));
        return true;
    };
    auto denied = [](CefAssetResponse& response) {
        int count = -1;
        char byte = '?';
        assert(!response.ready() && !response.size());
        assert(!response.read(&byte, 1, count) && count == 0 && byte == '?');
    };
    constexpr auto views = "views://internal/index.html";
    constexpr auto data = "appdata://files/log";

    // Missing browser, creation failure, or a late callback after owner loss
    // must never route a request through the fallback view ID.
    CefAssetResponse absent(browsers.find(91));
    assert(!absent.open(views, load));
    denied(absent);
    auto failed = std::make_shared<CefAssetOwner>(7, true, true);
    assert(!browsers.publish(91, failed));
    failed->retire();
    failed->activate();
    assert(!browsers.publish(91, failed));
    assert(!browsers.find(91));
    assert(!browsers.publish(91, nullptr));

    auto first = std::make_shared<CefAssetOwner>(7, true, false);
    documents.attach(7, first.get());
    documents.set(7, "first");
    first->activate();
    assert(browsers.publish(91, first));
    assert(browsers.publish(92, first));
    auto grant = browsers.find(91);
    CefAssetResponse request(grant), cancelled(grant), stale(grant);
    assert(!request.open(data, load));
    assert(!request.open("https://example.com", load));
    assert(!request.open("views2://files/log", load));
    assert(!request.open("appdata:/files/log", load));
    assert(!loads);
    assert(request.open(views, load));
    char buf[16] = {};
    int count = -1;
    assert(request.read(buf, 2, count) && count == 2 && std::string(buf, 2) == "fi");
    assert(cancelled.open(views, load));
    assert(cancelled.read(buf, 2, count));
    cancelled.cancel();
    denied(cancelled);
    assert(!cancelled.open(views, load));
    assert(request.ready());

    CefAssetResponse popup(browsers.find(92));
    assert(popup.open(views, load));
    browsers.close(92);
    denied(popup);
    assert(!browsers.find(92) && request.ready());
    assert(request.read(buf, 1, count) && count == 1 && buf[0] == 'r');

    // A handler created before reuse cannot start a new read, or finish
    // delivering an old one. Closing its browser leaves the new view alone.
    first->retire();
    auto second = std::make_shared<CefAssetOwner>(7, false, true);
    documents.attach(7, second.get());
    documents.set(7, "second");
    second->activate();
    assert(browsers.publish(93, second));
    assert(!browsers.publish(93, first));
    assert(!stale.open(views, load));
    assert(!browsers.find(91));
    denied(request);
    browsers.close(91);
    CefAssetResponse current(browsers.find(93));
    assert(!current.open(views, load));
    assert(loads == 3);
    assert(current.open(data, load));
    assert(current.read(buf, 4, count) && count == 4 && std::string(buf, 4) == "user");
    assert(browsers.publish(93, second));
    denied(current);

    // Cancellation and retirement can occur while Open is blocked in I/O.
    // Neither is allowed to turn into a response once that loader returns.
    for (bool cancel : {true, false}) {
        CefAssetResponse pending(browsers.find(93));
        bool called = false;
        assert(!pending.open(data, [&](uint32_t, bool, WebviewResponseBody& body) {
            called = true;
            std::thread teardown([&] {
                if (cancel) pending.cancel();
                else second->retire();
            });
            body.startFile() = "buffered";
            teardown.join();
            return true;
        }));
        assert(called);
        denied(pending);
    }
    browsers.close(93);
}

static void isolatedWebviewInit() {
    using namespace electrobun;
    nextWebviewInit = {true, false, false, false};
    // Two creators overlap without timing assumptions. The second one
    // must neither inherit nor consume the first one's pending settings.
    std::thread worker([] {
        auto defaults = takeWebviewInit();
        assert(defaults.views && !defaults.appData);
        nextWebviewInit = {false, true, true, true};
        auto trusted = takeWebviewInit();
        assert(trusted.views && trusted.appData && trusted.startPassthrough);
        auto nested = takeWebviewInit();
        assert(nested.views && !nested.appData && !nested.startPassthrough);
    });
    worker.join();
    auto restricted = takeWebviewInit();
    assert(!restricted.views && !restricted.appData && restricted.startTransparent);
    auto defaults = takeWebviewInit();
    assert(defaults.views && !defaults.appData && !defaults.startTransparent);
}

static void independentRendererTickets() {
    constexpr size_t perThread = 2048;
    std::array<std::thread, 4> creators;
    std::array<uint64_t, 4 * perThread> tickets;
    for (size_t i = 0; i < creators.size(); ++i) {
        creators[i] = std::thread([&, i] {
            for (size_t j = 0; j < perThread; ++j)
                tickets[i * perThread + j] = electrobun::nextOutputDocument();
        });
    }
    for (auto& creator : creators) creator.join();
    std::sort(tickets.begin(), tickets.end());
    assert(tickets.front() != 0);
    assert(std::adjacent_find(tickets.begin(), tickets.end()) == tickets.end());
}

int main() {
    independentRendererTickets();
    isolatedWebviewInit();
    assetAccess();
    assetReads();
    responseReads();
    ffiCopiesAndEmptyHTML();
    delayedCloseAndReuse();
    releaseAfterLastReader();
    concurrentReaders();
}
