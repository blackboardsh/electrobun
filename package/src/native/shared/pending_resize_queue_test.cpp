#include "pending_resize_queue.h"

#include <cassert>
#include <functional>
#include <thread>

namespace {
struct View {
	int size = 0;
	std::function<void()> onDestroy;
	~View() { if (onDestroy) onDestroy(); }
};
}

void runPendingResizeQueueTests() {
	const auto uiThread = std::this_thread::get_id();
	PendingResizeQueue<View> queue;
	auto first = std::make_shared<View>();
	auto sibling = std::make_shared<View>();
	auto other = std::make_shared<View>();
	queue.track(first, {});
	queue.track(sibling, {});
	queue.track(other, {});
	int releases = 0;
	first->onDestroy = sibling->onDestroy = [&] {
		assert(std::this_thread::get_id() == uiThread);
		++releases;
	};

	auto set = [&](View* key, int size) {
		return queue.enqueue(key, [size](View* view) { view->size = size; });
	};
	std::thread producer([&] {
		assert(set(first.get(), 10));
		for (int i = 11; i <= 100; ++i) assert(!set(first.get(), i));
		assert(set(sibling.get(), 20));
		assert(set(other.get(), 30));
	});
	producer.join();

	std::vector<int> deliveries;
	queue.drain([&](View& view) {
		deliveries.push_back(view.size);
		if (&view != first.get()) return;
		// Applying a frame may synchronously close its own parent, retiring
		// both children while this batch still contains their handles.
		queue.remove(first.get());
		queue.remove(sibling.get());
		first.reset();
		sibling.reset();
		assert(releases == 0);
		assert(view.size == 100);
		assert(!set(&view, 101));
		assert(view.size == 100);
		assert(!set(other.get(), 31));
	});
	assert((deliveries == std::vector<int>{100, 31}));
	assert(releases == 2);

	// A request for a view already being applied gets its own next turn.
	assert(set(other.get(), 40));
	queue.drain([&](View& view) {
		assert(view.size == 40);
		assert(set(&view, 41));
	});
	queue.drain([&](View& view) { deliveries.push_back(view.size); });
	assert((deliveries == std::vector<int>{100, 31, 41}));

	// Reusing the SDK slot cancels the pending frame even if another
	// subsystem still holds the old view. Late worker writes are ignored.
	assert(set(other.get(), 50));
	auto replacement = std::make_shared<View>();
	queue.track(replacement, other);
	std::thread late([&] {
		assert(!set(other.get(), 51));
		assert(set(replacement.get(), 60));
	});
	late.join();
	assert(other->size == 50);
	queue.remove(other.get());
	queue.drain([&](View& view) { deliveries.push_back(view.size); });
	assert((deliveries == std::vector<int>{100, 31, 41, 60}));

	// A last release can itself cancel another resize. Re-entering the
	// queue must be safe both on cancellation and at the end of a batch.
	auto last = std::make_shared<View>();
	queue.track(last, {});
	last->onDestroy = [&] {
		assert(std::this_thread::get_id() == uiThread);
		queue.remove(replacement.get());
		++releases;
	};
	assert(set(last.get(), 70));
	assert(set(replacement.get(), 80));
	auto* handle = last.get();
	last.reset();
	queue.remove(handle);
	assert(releases == 3);
	queue.drain([](View&) { assert(false); });
}
