#pragma once

#include <memory>
#include <string>

namespace electrobun {

// initWebview borrows its FFI arguments until it returns. WK's main-queue
// block and CEF's context-ready callback can both outlive that call. Share
// one immutable snapshot across block copies, including cancelled creation.
struct WebviewCreationStrings {
  std::string url, partition, preload, custom;

  static auto capture(const char *url, const char *partition,
                      const char *preload, const char *custom) {
    return std::make_shared<const WebviewCreationStrings>(
        WebviewCreationStrings{url ?: "", partition ?: "", preload ?: "", custom ?: ""});
  }
};

} // namespace electrobun
