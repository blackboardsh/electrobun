#pragma once

#import <Foundation/Foundation.h>
#include "../shared/callbacks.h"
#include <condition_variable>
#include <deque>
#include <mutex>
#include <string>
#include <thread>

namespace electrobun {

// AppKit can deliver a batch before the runtime registers its handler. A
// callback can change that handler or synchronously open more documents.
class MacURLOpenQueue {
public:
  void enqueue(NSArray<NSURL *> *urls) {
    std::unique_lock<std::mutex> lock(mutex_);
    for (NSURL *url in urls) {
      if (const char *text = url.absoluteString.UTF8String)
        pending_.emplace_back(text);
    }
    drain(lock);
  }

  void setHandler(URLOpenHandler handler) {
    std::unique_lock<std::mutex> lock(mutex_);
    handler_ = handler;
    // A different thread can retire the old callback after this returns.
    // Never wait on our own callback when it unregisters itself.
    if (delivering_ && delivering_ != handler && owner_ != std::this_thread::get_id()) {
      changed_.wait(lock, [this, previous = delivering_] { return delivering_ != previous; });
    }
    drain(lock);
  }

private:
  void drain(std::unique_lock<std::mutex> &lock) {
    if (delivering_) return;
    while (handler_ && !pending_.empty()) {
      auto handler = handler_;
      auto url = std::move(pending_.front());
      pending_.pop_front();
      delivering_ = handler;
      owner_ = std::this_thread::get_id();
      lock.unlock();
      handler(url.c_str());
      lock.lock();
      delivering_ = nullptr;
      changed_.notify_all();
    }
  }

  std::mutex mutex_;
  std::condition_variable changed_;
  std::deque<std::string> pending_;
  URLOpenHandler handler_ = nullptr;
  URLOpenHandler delivering_ = nullptr;
  std::thread::id owner_;
};

} // namespace electrobun
