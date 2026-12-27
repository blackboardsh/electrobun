// Standalone packaged CEF probe. The native callbacks model a host whose
// headers and body arrive asynchronously and whose reads are short.
#include "nativeWrapper.mm"
#include <cassert>
#include <algorithm>
#include <ctime>

static std::atomic<unsigned> opens, closes, offset;
static EBResourceReady resume;
static unsigned commits, responses;

static uint32_t openMock(uint32_t id, const char *origin, bool trusted, const char *url,
                         const char *range, EBResourceReady ready, uint64_t *request) {
  assert(id == 6 && trusted && !strcmp(origin, "views://fixture"));
  assert(!strcmp(url, "views://fixture/__electrobun_resource/file"));
  ++opens;
  assert(!strcmp(range, "bytes=2-5") && opens == 1);
  *request = 1;
  resume = ready;
  return 0;
}

static uint32_t readMock(uint64_t id, EBResourceHeaders *headers, uint8_t *dst,
                         uint32_t capacity, uint32_t *count) {
  static bool deferredHeaders = false, deferredBody = false;
  bool &deferred = headers ? deferredHeaders : deferredBody;
  if (!deferred) {
    deferred = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ resume(id); });
    return 8;
  }
  if (headers) {
    *headers = {8, 2, 4, 206, "text/plain"};
  } else {
    *count = std::min(2u, std::min(capacity, 4u - offset));
    memcpy(dst, &"CDEF"[offset], *count);
    offset += *count;
  }
  return 0;
}

static void closeMock(uint64_t id) {
  assert(id == 1 && offset == 4);
  ++closes;
}

static void lifecycleEvent(uint32_t id, uint32_t phase, const char *url, int32_t, const char *) {
  if (phase == lifecycle::committed && !strcmp(url, "views://fixture/index.html")) ++commits;
  if (phase == lifecycle::redirected) abort(); // No spurious redirects to about:blank.
}

static void listener(uint32_t id, const char *text) {
  fprintf(stderr, "Resource probe %s\n", text);
  if (!strcmp(text, "iframe-denied")) responses |= 1;
  else if (!strcmp(text, "range-ok") && commits == 1) responses |= 2;
  else if (!strcmp(text, "reload-denied") && commits == 2) responses |= 4;
  else abort();
}

// Open runs on a CEF worker and dispatches to the UI thread. Exercise the
// same handler directly without interrupting the resource page's navigation.
static std::atomic<bool> checkedHTML;
static void checkInlineHTML() {
  auto request = CefRequest::Create();
  request->SetURL("views://internal/index.html");
  setWebviewHTMLContent(70, "original");
  setWebviewHTMLContent(71, "independent");
  CefRefPtr<ElectrobunSchemeHandler> handler = new ElectrobunSchemeHandler(70);
  bool handled = false;
  assert(handler->Open(request, handled, nullptr) && handled);
  auto response = CefResponse::Create();
  int64_t length = -1;
  CefString redirect;
  handler->GetResponseHeaders(response, length, redirect);
  assert(length == 8 && response->GetMimeType().ToString() == "text/html");
  char chunk[3];
  int count = 0;
  assert(handler->Read(chunk, 3, count, nullptr) && count == 3);
  std::string result(chunk, count);
  setWebviewHTMLContent(70, "replacement");
  while (handler->Read(chunk, 3, count, nullptr)) result.append(chunk, count);
  assert(result == "original" && count == 0);
  setWebviewHTMLContent(70, "");
  assert(handler->Open(request, handled, nullptr));
  assert(!handler->Read(chunk, 3, count, nullptr) && count == 0);
  setWebviewHTMLContent(70, nullptr);
  assert(handler->Open(request, handled, nullptr));
  result.clear();
  while (handler->Read(chunk, 3, count, nullptr)) result.append(chunk, count);
  assert(result == "<html><body>No content set</body></html>");
  request->SetURL("appdata://internal/index.html");
  assert(!handler->Open(request, handled, nullptr));
  assert(!handler->Read(chunk, 3, count, nullptr));
  assert(*webviewHTML.snapshot(71) == "independent");
  setWebviewHTMLContent(71, nullptr);
}

// Optional paired fixture. Include the same request creation, 64 KiB reads,
// and byte checks in each run. CPU is sampled on the main thread only.
static CefRefPtr<ElectrobunSchemeHandler> fixtureHandler(uint32_t id) {
  return new ElectrobunSchemeHandler(id);
}

static void benchmarkAsset(const char *source, size_t size, char marker) {
  const auto url = std::string("views://fixture/") + source + "-" + std::to_string(size) + ".bin";
  const std::string expected(size, marker);
  char chunk[64 * 1024];
  auto read = [&] {
    @autoreleasepool {
      auto request = CefRequest::Create();
      request->SetURL(url);
      auto handler = fixtureHandler(70);
      bool handled = false;
      assert(handler->Open(request, handled, nullptr) && handled);
      size_t offset = 0;
      int count = 0;
      while (handler->Read(chunk, sizeof(chunk), count, nullptr)) {
        assert(count > 0 && offset + count <= size);
        assert(!memcmp(chunk, expected.data() + offset, count));
        offset += count;
      }
      assert(offset == size && !count);
    }
  };
  for (int i = 0; i < 8; ++i) read();
  const size_t n = size == 4096 ? 300 : 100;
  std::vector<uint64_t> samples(n);
  __block uint64_t last = 0, gap = 0, mainCPU = 0;
  auto timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  void (^pulse)(void) = ^{
    const auto now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    gap = std::max(gap, now - last);
    last = now;
  };
  dispatch_source_set_event_handler(timer, pulse);
  dispatch_sync(dispatch_get_main_queue(), ^{
    last = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    mainCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC),
                              NSEC_PER_MSEC, 0);
    dispatch_resume(timer);
  });
  const auto start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
  for (auto& sample : samples) {
    const auto t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    read();
    sample = clock_gettime_nsec_np(CLOCK_MONOTONIC) - t0;
  }
  const auto wall = clock_gettime_nsec_np(CLOCK_MONOTONIC) - start;
  dispatch_sync(dispatch_get_main_queue(), ^{
    dispatch_source_cancel(timer);
    pulse();
    mainCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - mainCPU;
  });
  std::sort(samples.begin(), samples.end());
  printf("CEF_ASSET {\"source\":\"%s\",\"bytes\":%zu,\"n\":%zu,\"wall_ms\":%.3f,"
         "\"main_cpu_ms\":%.3f,\"max_main_gap_ms\":%.3f,\"p50_us\":%.3f,\"p95_us\":%.3f}\n",
         source, size, n, wall / 1e6, mainCPU / 1e6, gap / 1e6,
         samples[n / 2] / 1e3, samples[n * 95 / 100 - 1] / 1e3);
  fflush(stdout);
}

static int runAssetBenchmark() {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    @autoreleasepool {
      for (int round = 0; round < 3; ++round) {
        for (size_t size : {4096, 1048576}) {
          benchmarkAsset("flat", size, 'F');
          benchmarkAsset("asar", size, 'A');
        }
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ CefQuitMessageLoop(); });
  });
  CefRunMessageLoop();
  CefShutdown();
  return 0;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    [ElectrobunNSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    CefSettings settings;
    settings.no_sandbox = true;
    settings.windowless_rendering_enabled = true;
    NSString *container = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
    CefString(&settings.root_cache_path) = [container stringByAppendingPathComponent:@"profile"].UTF8String;
    CefString(&settings.browser_subprocess_path) = [container stringByAppendingPathComponent:
        @"Frameworks/Fixture Helper.app/Contents/MacOS/Fixture Helper"].UTF8String;
    CefString(&settings.framework_dir_path) = [container stringByAppendingPathComponent:
        @"Frameworks/Chromium Embedded Framework.framework"].UTF8String;
    CefString(&settings.main_bundle_path) = NSBundle.mainBundle.bundlePath.UTF8String;
    CefMainArgs args(argc, argv);
    g_app = new ElectrobunApp();
    if (!CefInitialize(args, settings, g_app, nullptr)) return 2;
    const char *bench = getenv("ELECTROBUN_CEF_ASSET_BENCH");
    if (bench && !strcmp(bench, "1")) return runAssetBenchmark();
    setWebviewHTMLContent(6, "ignored before startup");
    assert(!getWebviewHTMLContent(6));
    globalAbstractViews = [NSMutableDictionary new];
    webviewHTMLReady.store(true); // This fixture initializes without startEventLoop.
    setWebviewHTMLContent(6, "preloaded");
    useCEF = true;
    NSRect bounds = NSMakeRect(0, 0, 320, 200);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = [[ContainerView alloc] initWithFrame:bounds];
    auto view = initWebview(6, window, "cef", "", 0, 0, 320, 200, false, "", nullptr,
                            nullptr, listener, nullptr, nullptr, "", "", "", true, true);
    const char *preloaded = getWebviewHTMLContent(6);
    setWebviewHTMLContent(6, "");
    const char *empty = getWebviewHTMLContent(6);
    assert(empty && !*empty);
    free((void *)empty);
    const char *malformed = "\x01\xa9";
    setWebviewHTMLContent(6, malformed);
    NSString *expected = [NSString stringWithUTF8String:malformed];
    const char *actual = getWebviewHTMLContent(6);
    assert(expected ? actual && !strcmp(actual, expected.UTF8String) : !actual);
    free((void *)actual);
    assert(preloaded && !strcmp(preloaded, "preloaded"));
    free((void *)preloaded);
    const char *utf8 = "\xef\xbb\xbf" "你好";
    setWebviewHTMLContent(6, utf8);
    const char *normalized = getWebviewHTMLContent(6);
    assert(normalized && !strcmp(normalized, [NSString stringWithUTF8String:utf8].UTF8String));
    free((void *)normalized);
    setWebviewHTMLContent(6, nullptr);
    assert(!getWebviewHTMLContent(6));
    setWebviewHTMLContent(6, "retire with view");
    NSData *response = inlineHTMLData(6);
    setWebviewLifecycleHandler(lifecycleEvent);
    uint32_t result = electrobunNativeInstallWebviewResources(
        6, "views://fixture", openMock, readMock, closeMock);
    assert(result == 0);
    [view loadURL:"views://fixture/index.html"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      assert(checkedHTML.load() && webviewHTML.snapshot(6));
      webviewRemove(view);
      assert(!getWebviewHTMLContent(6));
      assert([response isEqualToData:[@"retire with view" dataUsingEncoding:NSUTF8StringEncoding]]);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        CefQuitMessageLoop();
      });
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @autoreleasepool { checkInlineHTML(); }
      checkedHTML.store(true);
    });
    CefRunMessageLoop();
    CefShutdown();
    return responses == 7 && opens == 1 && closes == 1 ? 0 : 3;
  }
}
