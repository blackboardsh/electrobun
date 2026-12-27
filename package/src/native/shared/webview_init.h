#pragma once

namespace electrobun {

// The legacy setters and initWebview run on one calling thread. Snapshot
// before validation or dispatch: the UI thread can service other creators.
struct WebviewInit {
    bool startTransparent = false;
    bool startPassthrough = false;
    bool views = true;
    bool appData = false;
};

static thread_local WebviewInit nextWebviewInit;

static WebviewInit takeWebviewInit() {
    const auto options = nextWebviewInit;
    nextWebviewInit = {};
    return options;
}

} // namespace electrobun
