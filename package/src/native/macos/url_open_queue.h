#pragma once

#import <Foundation/Foundation.h>
#include "../shared/callbacks.h"
#include <condition_variable>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>

namespace electrobun {

// AppKit can deliver a batch before the runtime registers its handler. A
// callback can change that handler or synchronously open more documents.
class MacURLOpenQueue {
public:
  // An app that has not opted in may never register a handler. Bound the
  // pre-registration backlog too, and leave earlier opens intact on overflow.
  static constexpr size_t maxCount = 128;
  static constexpr size_t maxURL = 256 * 1024;
  static constexpr size_t maxBytes = 2 * 1024 * 1024;

  bool continueActivity(NSUserActivity *activity) {
    if (![activity.activityType isEqualToString:NSUserActivityTypeBrowsingWeb]) return false;
    NSURL *url = activity.webpageURL;
    NSString *scheme = url.scheme.lowercaseString;
    if (!url.host.length || !([scheme isEqual:@"https"] || [scheme isEqual:@"http"])) return false;
    return enqueue(@[url]) == 1;
  }

  size_t enqueue(NSArray<NSURL *> *urls) {
    size_t accepted = 0;
    std::unique_lock<std::mutex> lock(mutex_);
    for (NSURL *url in urls) {
      if (pending_.size() == maxCount) break;
      const char *text = url.absoluteString.UTF8String;
      if (!text) continue;
      const size_t length = strnlen(text, maxURL + 1);
      if (!length || length > maxURL || length > maxBytes - pendingBytes_) continue;
      pending_.emplace_back(text, length);
      pendingBytes_ += length;
      ++accepted;
    }
    drain(lock);
    return accepted;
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
      pendingBytes_ -= url.size();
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
  size_t pendingBytes_ = 0;
  URLOpenHandler handler_ = nullptr;
  URLOpenHandler delivering_ = nullptr;
  std::thread::id owner_;
};

} // namespace electrobun
