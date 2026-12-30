#include "url_open_queue.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <future>
#include <unistd.h>
#include <vector>

static electrobun::MacURLOpenQueue urls;
static std::vector<std::string> received;

static void collect(const char *url) {
  received.emplace_back(url);
}

static void nested(const char *url) {
  received.emplace_back(url);
  urls.enqueue(@[[NSURL URLWithString:@"myapp://nested"]]);
  urls.setHandler(collect);
  // Both URLs from the original AppKit event precede the nested open.
  assert(received.size() == 1);
}

static void detach(const char *url) {
  collect(url);
  urls.setHandler(nullptr);
}

static std::atomic<bool> started{false}, resumeDelivery{false};
static void paused(const char *url) {
  started = true;
  while (!resumeDelivery) std::this_thread::yield();
  collect(url);
}

int main() {
  alarm(15); // Catch attempts to enter the runtime with the queue locked.
  @autoreleasepool {
    NSUserActivity *activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    assert(!urls.continueActivity(activity));
    activity.webpageURL = [NSURL URLWithString:@"https://example.com/start?code=a%2Bb#end"];
    NSUserActivity *other = [[NSUserActivity alloc] initWithActivityType:@"app.unrelated"];
    other.webpageURL = activity.webpageURL;
    assert(!urls.continueActivity(other));
    assert(urls.continueActivity(activity));
    assert(received.empty());
    urls.setHandler(collect);
    activity.webpageURL = [NSURL URLWithString:@"https://example.com/next"];
    assert(urls.continueActivity(activity));
    assert((received == std::vector<std::string>{
      "https://example.com/start?code=a%2Bb#end", "https://example.com/next"}));
    urls.setHandler(nullptr);
    received.clear();

    std::string expectedFile;
    @autoreleasepool {
      NSURL *file = [NSURL fileURLWithPath:@"/tmp/spaces é.txt"];
      expectedFile = file.absoluteString.UTF8String;
      urls.enqueue(@[[NSURL URLWithString:@"myapp://oauth?state=a%2Bb"],
                     file]);
    }
    urls.setHandler(nullptr);
    assert(received.empty());
    urls.setHandler(nested);
    assert((received == std::vector<std::string>{
      "myapp://oauth?state=a%2Bb", expectedFile, "myapp://nested"}));

    received.clear();
    urls.setHandler(detach);
    NSURL *duplicate = [NSURL URLWithString:@"myapp://again"];
    urls.enqueue(@[duplicate, duplicate]);
    assert(received.size() == 1);
    urls.setHandler(nullptr);
    urls.setHandler(collect);
    urls.setHandler(collect);
    assert((received == std::vector<std::string>{"myapp://again", "myapp://again"}));

    // A warm open during a worker's cold flush cannot overtake that flush.
    received.clear();
    urls.setHandler(nullptr);
    urls.enqueue(@[[NSURL URLWithString:@"myapp://cold"]]);
    std::thread worker([] { urls.setHandler(paused); });
    while (!started) std::this_thread::yield();
    urls.enqueue(@[[NSURL URLWithString:@"myapp://warm"]]);
    resumeDelivery = true;
    worker.join();
    assert((received == std::vector<std::string>{"myapp://cold", "myapp://warm"}));

    // A retiring worker can release its callback as soon as unregister returns.
    received.clear();
    started = false;
    resumeDelivery = false;
    urls.setHandler(nullptr);
    urls.enqueue(@[duplicate]);
    std::thread sender([] { urls.setHandler(paused); });
    while (!started) std::this_thread::yield();
    std::promise<void> retiring;
    auto unregister = std::async(std::launch::async, [&] {
      retiring.set_value();
      urls.setHandler(nullptr);
    });
    retiring.get_future().wait();
    assert(unregister.wait_for(std::chrono::milliseconds(25)) == std::future_status::timeout);
    resumeDelivery = true;
    sender.join();
    unregister.get();
    urls.enqueue(@[duplicate]);
    assert(received.size() == 1);
    urls.setHandler(collect);
    assert(received.size() == 2);

    received.clear();
    urls.setHandler(nullptr);
    for (size_t i = 0; i < urls.maxCount; ++i)
      assert(urls.enqueue(@[duplicate]) == 1);
    assert(urls.enqueue(@[[NSURL URLWithString:@"myapp://overflow"]]) == 0);
    urls.setHandler(collect);
    assert(received.size() == urls.maxCount);
    for (const auto &s : received) assert(s == "myapp://again");
    assert(urls.enqueue(@[duplicate]) == 1);

    urls.setHandler(nullptr);
    NSString *longText = [@"myapp://" stringByPaddingToLength:urls.maxURL
        withString:@"x" startingAtIndex:0];
    NSURL *longURL = [NSURL URLWithString:longText];
    assert(longURL);
    for (size_t i = 0; i < urls.maxBytes / urls.maxURL; ++i)
      assert(urls.enqueue(@[longURL]) == 1);
    assert(urls.enqueue(@[duplicate]) == 0);
    urls.setHandler(collect);
    assert(urls.enqueue(@[duplicate]) == 1);
  }
  std::puts("macOS URL delivery passed");
}
