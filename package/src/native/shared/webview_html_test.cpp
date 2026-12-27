#include "webview_html.h"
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

int main() {
    ffiCopiesAndEmptyHTML();
    delayedCloseAndReuse();
    releaseAfterLastReader();
    concurrentReaders();
}
