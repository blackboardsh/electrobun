#pragma once

#include <algorithm>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

// The FFI supplies opaque addresses. Never dereference a handle until a live
// registration has pinned its owner in the UI batch. Removal can happen even
// while a different view's resize callback is draining that same batch.
template<class View>
class PendingResizeQueue {
public:
	void track(const std::shared_ptr<View>& view, const std::shared_ptr<View>& previous) {
		if (previous && previous != view) remove(previous.get());
		std::lock_guard<std::mutex> lock(mutex_);
		live_.try_emplace(view.get(), Entry{view});
	}

	// Only store pending metadata here. Resource changes and application
	// callbacks run in drain(), outside the lock. A repeated request updates
	// that metadata without another allocation or dispatcher wake.
	template<class Store>
	bool enqueue(View* handle, Store store) {
		std::lock_guard<std::mutex> lock(mutex_);
		auto it = live_.find(handle);
		if (it == live_.end()) return false;
		auto& entry = it->second;
		const bool first = !entry.queued;
		if (first) {
			auto view = entry.owner.lock();
			if (!view) return false;
			queue_.push_back(std::move(view));
			entry.queued = true;
		}
		// The owner stays in queue_ or the active UI batch until after
		// this lock is released. Never take the last reference on a worker.
		store(handle);
		return first;
	}

	template<class Apply>
	void drain(Apply apply) {
		std::vector<std::shared_ptr<View>> batch;
		{
			std::lock_guard<std::mutex> lock(mutex_);
			batch.swap(queue_);
		}
		for (const auto& view : batch) {
			{
				std::lock_guard<std::mutex> lock(mutex_);
				auto it = live_.find(view.get());
				if (it == live_.end()) continue;
				it->second.queued = false;
			}
			apply(*view);
		}
	}

	// Call before releasing the registry's owner. If the UI has already
	// taken the batch, the membership check above skips the retired view.
	void remove(View* handle) {
		std::shared_ptr<View> retired;
		{
			std::lock_guard<std::mutex> lock(mutex_);
			auto it = live_.find(handle);
			if (it == live_.end()) return;
			const bool queued = it->second.queued;
			live_.erase(it);
			if (!queued) return;
			auto item = std::find_if(queue_.begin(), queue_.end(),
				[handle](const auto& view) { return view.get() == handle; });
			if (item != queue_.end()) {
				retired = std::move(*item);
				queue_.erase(item);
			}
		}
		// Destructors can re-enter the queue.
	}

private:
	struct Entry {
		std::weak_ptr<View> owner;
		bool queued = false;
	};
	std::mutex mutex_;
	std::unordered_map<View*, Entry> live_;
	std::vector<std::shared_ptr<View>> queue_;
};
