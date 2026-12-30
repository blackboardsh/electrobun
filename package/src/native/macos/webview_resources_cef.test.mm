// Standalone packaged CEF probe. The native callbacks model a host whose
// headers and body arrive asynchronously and whose reads are short.
// Only the synthetic Dawn library handle routes to the CPU double. Keep
// the real platform wrapper, renderer, timers and window delegate in use.
#include <dlfcn.h>
static void *fixtureLookup(void *handle, const char *name);
#define dlsym fixtureLookup
#include "nativeWrapper.mm"
#undef dlsym
#include "../shared/cef_output_pdf_fixture.h"
#include "../shared/wgpu_cube_fake.h"
#include <cassert>
#include <algorithm>
#include <ctime>
#include <thread>

static void *fixtureLookup(void *handle, const char *name) {
  namespace fake = electrobun::cube::fake;
  if (handle == &fake::gpu) return reinterpret_cast<void *>(fake::lookup(name));
  return dlsym(handle, name);
}

// Keep the real browsers alive until each independent probe finishes. Cold
// renderer startup can consume nearly the entire old six-second delay.
static dispatch_group_t resourceProbes;

// Each dispatch is a FIFO barrier behind the API commands under test. Drive
// ticks explicitly so the probe never waits for a display refresh or a GPU.
namespace cubeLifecycle {
namespace fake = electrobun::cube::fake;
static constexpr uint32_t viewID = 79;
static bool destroyed, finished;
static __weak NSView *surfaceOwner;
static void *originalLibrary;

static void checkRunning(AbstractView *owner) {
  assert(g_cubeSession && g_cubeTimer && !dispatch_source_testcancel(g_cubeTimer));
  assert(g_cubeView && g_cubeView == owner.nsView && g_cubeView.window);
  surfaceOwner = g_cubeView;
}

static void checkStopped(dispatch_source_t timer) {
  assert(dispatch_source_testcancel(timer));
  assert(!g_cubeSession && !g_cubeTimer && !g_cubeView && !surfaceOwner);
  fake::checkHandles(true);
}

static void deliverRetiredAdapter() {
  const auto before = fake::releases();
  fake::deliverAdapter();
  fake::awaitRelease(before + 1);
}

static void checkClose(NSWindow *window, bool shutdown) {
  auto owner = initWGPUView(viewID, window, 0, 0, 64, 64, false, false, false);
  wgpuRunGPUTest(owner);
  dispatch_async(dispatch_get_main_queue(), ^{
    checkRunning(owner);
    auto timer = g_cubeTimer;
    if (shutdown) {
      // Exercise the shutdown cleanup without quitting the CEF message loop.
      closeGPUInteractions(nil);
    } else {
      // The queued command must stay retired while the JS owner is registered.
      wgpuRunGPUTest(owner);
      closeWindow(window);
      assert(((ElectrobunWindow *)window).webFocusClosing);
    }
    checkStopped(timer);
    deliverRetiredAdapter();
    dispatch_async(dispatch_get_main_queue(), ^{
      checkStopped(timer);
      wgpuViewRemove(owner);
      assert(!globalWGPUViews[@(viewID)]);
      if (shutdown) return checkClose(window, false);
      wgpuLibHandle = originalLibrary;
      finished = true;
      dispatch_group_leave(resourceProbes);
    });
  });
}

static void checkNestedClose(NSWindow *window) {
  auto owner = initWGPUView(viewID, window, 0, 0, 64, 64, false, false, false);
  fake::gpu.beforeAdapterRequest = [] {
    fake::gpu.beforeAdapterRequest = nullptr;
    surfaceOwner = g_cubeView;
    assert(surfaceOwner.window);
    closeGPUInteractions(nil);
    assert(!g_cubeTimer && !g_cubeSession && !g_cubeView);
  };
  wgpuRunGPUTest(owner);
  dispatch_async(dispatch_get_main_queue(), ^{
    assert(!fake::gpu.beforeAdapterRequest && !surfaceOwner);
    assert(!g_cubeTimer && !g_cubeSession && !g_cubeView);
    deliverRetiredAdapter();
    fake::checkHandles(true);
    wgpuViewRemove(owner);
    checkClose(window, true);
  });
}

static void checkNestedPresent(NSWindow *window, bool remove) {
  auto owner = initWGPUView(viewID, window, 0, 0, 64, 64, false, false, false);
  wgpuRunGPUTest(owner);
  dispatch_async(dispatch_get_main_queue(), ^{
    checkRunning(owner);
    auto timer = g_cubeTimer;
    fake::deliverAdapter();
    CAMetalLayer *layer = (CAMetalLayer *)owner.nsView.layer;
    auto drawable = owner.nsView;
    auto close = +[] {
      fake::gpu.beforePresent = nullptr;
      closeGPUInteractions(nil);
      assert(!g_cubeSession && !g_cubeTimer && !g_cubeView);
      // The surface must be released only after leaving the driver.
      assert(surfaceOwner.window);
    };
    auto detach = +[] {
      fake::gpu.beforePresent = nullptr;
      WGPUViewImpl *target = globalWGPUViews[@(viewID)];
      wgpuViewRemove(target);
      assert(!g_cubeSession && !g_cubeTimer && !g_cubeView);
      assert(target.isRemoved && !globalWGPUViews[@(viewID)] && surfaceOwner.window);
    };
    fake::gpu.beforePresent = remove ? detach : close;
    tickCube(layer);
    assert(!fake::gpu.beforePresent);
    checkStopped(timer);
    if (remove) assert(!drawable.superview && !owner.nsView);
    wgpuViewRemove(owner);
    if (!remove) return checkNestedPresent(window, true);
    checkNestedClose(window);
  });
}

static void checkRendering(NSWindow *window, AbstractView *owner) {
  checkRunning(owner);
  fake::deliverAdapter();
  CAMetalLayer *layer = (CAMetalLayer *)owner.nsView.layer;
  tickCube(layer);
  assert(fake::gpu.presentations && fake::gpu.alpha == WGPUCompositeAlphaMode_Premultiplied);
  const auto primary = fake::gpu.pipeline;
  const auto width = fake::gpu.width;
  wgpuToggleGPUTestShader(owner);
  wgpuViewSetFrame(owner, 0, 0, 40, 32);
  drainPendingResizes();
  dispatch_async(dispatch_get_main_queue(), ^{
    checkRunning(owner);
    tickCube(layer);
    assert(fake::gpu.pipeline != primary && fake::gpu.width != width);
    assert(fake::gpu.width == layer.drawableSize.width && fake::gpu.height == layer.drawableSize.height);
    auto timer = g_cubeTimer;
    wgpuViewSetUIDestroyHandler(owner, nullptr, [](void *) {
      assert(!g_cubeSession && !g_cubeTimer);
      destroyed = true;
    });
    wgpuRunGPUTest(owner);
    wgpuViewRemove(owner);
    assert(destroyed);
    checkStopped(timer);
    checkNestedPresent(window, false);
  });
}

static void run() {
  for (int scale : {1, 2}) {
    const auto pixels = CGSizeMake(64 * scale, 32 * scale);
    const auto bounds = NSMakeRect(3, 5, 64, 32);
    for (bool flipped : {false, true}) {
      const auto mid = cubeFrame(pixels, bounds, NSMakePoint(35, 21), flipped, true);
      assert(mid.width == pixels.width && mid.height == pixels.height);
      assert(mid.mouseX == 0.5f && mid.mouseY == 0.5f && mid.mouseDown == 1);
      const auto first = cubeFrame(pixels, bounds, NSMakePoint(3, flipped ? 5 : 37), flipped, false);
      const auto last = cubeFrame(pixels, bounds, NSMakePoint(69, flipped ? 37 : 5), flipped, false);
      assert(first.mouseX == 0 && first.mouseY == 0 && first.mouseDown == 0);
      assert(last.mouseX == 1 && last.mouseY == 1);
    }
  }
  auto window = createWindowWithFrameAndStyleFromWorker(viewID, 0, 0, 64, 64,
      NSWindowStyleMaskBorderless, "default", false, 0, 0,
      nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
  originalLibrary = wgpuLibHandle;
  wgpuLibHandle = &fake::gpu;
  fake::gpu.delayAdapter = true;
  fake::gpu.beforeSurfaceRelease = [] {
    assert(NSThread.isMainThread && surfaceOwner.window);
    surfaceOwner = nil;
  };
  const auto before = g_cubeGeneration;
  auto first = initWGPUView(viewID, window, 0, 0, 64, 64, false, false, false);
  wgpuRunGPUTest(first); // Attachment is still queued.
  dispatch_async(dispatch_get_main_queue(), ^{
    checkRunning(first);
    auto timer = g_cubeTimer;
    NSView *oldDrawable = first.nsView;
    ContainerView *container = (ContainerView *)oldDrawable.superview;
    assert([container.abstractViews containsObject:first]);
    wgpuRunGPUTest(first);
    auto replacement = initWGPUView(viewID, window, 0, 0, 64, 64, false, false, false);
    checkStopped(timer);
    assert(first.isRemoved && !first.nsView && !oldDrawable.superview);
    assert(![container.abstractViews containsObject:first]);
    deliverRetiredAdapter();
    fake::checkHandles(true);
    wgpuRunGPUTest(replacement);
    wgpuRunGPUTest(first);
    dispatch_async(dispatch_get_main_queue(), ^{
      assert(g_cubeGeneration == before + 2);
      wgpuViewRemove(first);
      assert(globalWGPUViews[@(viewID)] == replacement);
      checkRendering(window, replacement);
    });
  });
}
} // namespace cubeLifecycle

// Both Core registries start at ID 1. Removing the older view from one
// container must leave its newer sibling attached and able to resize.
static void checkMixedContainerIDs() {
  for (bool gpuFirst : {false, true}) {
    ContainerView *container = [[ContainerView alloc] initWithFrame:NSMakeRect(0, 0, 64, 64)];
    AbstractView *page = [WKWebViewImpl new];
    AbstractView *gpu = [WGPUViewImpl new];
    page.webviewId = 1;
    gpu.webviewId = 1;
    AbstractView *first = gpuFirst ? gpu : page;
    AbstractView *last = gpuFirst ? page : gpu;
    [container addAbstractView:first];
    [container addAbstractView:last];
    [container removeAbstractView:first];
    assert(container.abstractViews.count == 1 && container.abstractViews.firstObject == last);
    assert(![first storePendingResize:container.bounds parsedMasks:nil]);
    assert([last storePendingResize:container.bounds parsedMasks:nil]);
    [container removeAbstractView:last];
    assert(!container.abstractViews.count);
  }

  // A late cleanup must not unregister a newer browser under that same ID.
  WKWebViewImpl *old = [WKWebViewImpl new];
  WKWebViewImpl *current = [WKWebViewImpl new];
  old.webviewId = 1;
  current.webviewId = 1;
  globalAbstractViews[@1] = current;
  webviewRemove(old);
  assert(old.isRemoved && globalAbstractViews[@1] == current);
  [current remove];
  assert(!globalAbstractViews[@1]);
}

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
  const unsigned before = responses;
  if (!strcmp(text, "iframe-denied")) responses |= 1;
  else if (!strcmp(text, "range-ok") && commits == 1) responses |= 2;
  else if (!strcmp(text, "reload-denied") && commits == 2) responses |= 4;
  else abort();
  assert(before != responses);
  if (responses == 7) dispatch_group_leave(resourceProbes);
}

static std::atomic<bool> checkedRoot;
static void rootListener(uint32_t id, const char *text) {
  assert(id == 74 && !strcmp(text, "original/original"));
  checkedRoot.store(true);
  dispatch_group_leave(resourceProbes);
}

static MacCEFGrant fixtureAssets;

static CefRefPtr<ElectrobunSchemeHandler> fixtureHandler(uint32_t id) {
  assert(id == fixtureAssets->view);
  return new ElectrobunSchemeHandler(fixtureAssets);
}

// Use a disposable app identifier captured before any CEF threads start.
// The loader must use this grant even after the process defaults are reset.
static void checkAppData(const MacCEFGrant& grant) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *base = NSSearchPathForDirectoriesInDomains(
      NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
  NSString *app = [base stringByAppendingPathComponent:
      [NSString stringWithUTF8String:grant->identifier.c_str()]];
  assert([app.lastPathComponent hasPrefix:@"dev.electrobun.asset-probe."]);
  assert(![files fileExistsAtPath:app]);
  NSString *fixture = [app stringByAppendingPathComponent:@"test/fixture"];
  assert([files createDirectoryAtPath:fixture withIntermediateDirectories:YES attributes:nil error:nil]);
  NSString *file = [fixture stringByAppendingPathComponent:@"allowed.txt"];
  NSString *outside = [app stringByAppendingPathComponent:@"outside.txt"];
  assert([@"inside" writeToFile:file atomically:NO encoding:NSUTF8StringEncoding error:nil]);
  assert([@"outside" writeToFile:outside atomically:NO encoding:NSUTF8StringEncoding error:nil]);
  assert([files createSymbolicLinkAtPath:[fixture stringByAppendingPathComponent:@"escape.txt"]
                     withDestinationPath:outside error:nil]);

  CefRefPtr<ElectrobunSchemeHandler> handler = new ElectrobunSchemeHandler(grant);
  auto request = CefRequest::Create();
  request->SetURL("appdata://fixture/allowed.txt?query");
  bool handled = false;
  char bytes[16];
  int count = 0;
  const bool positive = handler->Open(request, handled, nullptr) && handled &&
      handler->Read(bytes, sizeof(bytes), count, nullptr) && count == 6 && !memcmp(bytes, "inside", 6);
  request->SetURL("appdata://fixture/escape.txt");
  const bool escaped = handler->Open(request, handled, nullptr);
  request->SetURL("appdata://fixture/%2e%2e%2Foutside.txt");
  const bool traversed = handler->Open(request, handled, nullptr);
  request->SetURL("views://fixture/index.html");
  const bool views = handler->Open(request, handled, nullptr);
  assert([files removeItemAtPath:app error:nil]);
  assert(positive && !escaped && !traversed && !views);
}

// Keep the main queue unavailable until the worker finishes a packaged read.
// A synchronous dispatch to main would time out instead of hanging the suite.
static void checkWorkerAssets(bool benchmark, MacCEFGrant appData) {
  NSString *customRoot = [packagedResources() stringByAppendingPathComponent:
      @"app/views/fixture/__electrobun_resource"];
  assert(readViewsFileWithRoot("views://file", customRoot).length > 0);
  assert(!readViewsFileWithRoot("views://fixture/index.html", customRoot));
  const int browser = -70;
  int first, second;
  auto live = std::make_shared<MacCEFAssets>(70, true, false, &first);
  auto denied = std::make_shared<MacCEFAssets>(70, false, false, &second);
  publishBrowserAssets(browser, live);
  dispatch_semaphore_t finished = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    @autoreleasepool {
      if (!benchmark) checkAppData(appData);
      auto request = CefRequest::Create();
      request->SetURL("views://fixture/index.html");
      CefRefPtr<ElectrobunSchemeHandler> handler =
          new ElectrobunSchemeHandler(assetsForBrowser(browser));
      bool handled = false;
      CefRefPtr<ElectrobunSchemeHandlerFactory> factory = new ElectrobunSchemeHandlerFactory();
      auto detached = factory->Create(nullptr, nullptr, "views", request);
      assert(detached && !detached->Open(request, handled, nullptr));
      assert(handler->Open(request, handled, nullptr) && handled);
      char bytes[8];
      int count = 0;
      assert(handler->Read(bytes, sizeof(bytes), count, nullptr) && count == sizeof(bytes));
      publishBrowserAssets(browser, denied);
      // Completion of the previous request cannot serve even one more chunk.
      assert(!handler->Read(bytes, sizeof(bytes), count, nullptr) && !count);
      assert(!handler->Open(request, handled, nullptr));
      revokeViewAssets(live->view, live->owner);
      assert(assetsForBrowser(browser) == denied);
      handler = new ElectrobunSchemeHandler(assetsForBrowser(browser));
      assert(!handler->Open(request, handled, nullptr));
      revokeBrowserAssets(browser);
      assert(!assetsForBrowser(browser));
      handler = new ElectrobunSchemeHandler(assetsForBrowser(browser));
      assert(!handler->Open(request, handled, nullptr));
      handler = fixtureHandler(70);
      assert(handler->Open(request, handled, nullptr));
      handler->Cancel();
      assert(!handler->Read(bytes, sizeof(bytes), count, nullptr) && !count);
      assert(!handler->Open(request, handled, nullptr));

      handler = fixtureHandler(70);
      request->SetURL("views://fixture/empty.bin");
      assert(handler->Open(request, handled, nullptr));
      assert(!handler->Read(bytes, sizeof(bytes), count, nullptr) && !count);
      if (benchmark) {
        request->SetURL("views://fixture/asar-1048576.bin");
        for (int i = 0; i < 12; ++i) {
          assert(handler->Open(request, handled, nullptr));
          auto response = CefResponse::Create();
          int64_t length = -1;
          CefString redirect;
          handler->GetResponseHeaders(response, length, redirect);
          assert(length == 1048576);
          assert(handler->Read(bytes, sizeof(bytes), count, nullptr));
          assert(count == sizeof(bytes) && !memcmp(bytes, "AAAAAAAA", sizeof(bytes)));
        }
      }
    }
    dispatch_semaphore_signal(finished);
  });
  if (benchmark) {
    for (int i = 0; i < 12; ++i) {
      @autoreleasepool {
        NSData *data = readViewsFile("views://fixture/asar-4096.bin");
        assert(data.length == 4096 && !memcmp(data.bytes, "AAAAAAAA", 8));
      }
    }
  }
  assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
}

// Exercise the same handler without interrupting the resource page's navigation.
static std::atomic<bool> checkedHTML;
static void checkInlineHTML() {
  auto request = CefRequest::Create();
  request->SetURL("views://internal/index.html");
  setWebviewHTMLContent(70, "original");
  setWebviewHTMLContent(71, "independent");
  CefRefPtr<ElectrobunSchemeHandler> handler = fixtureHandler(70);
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

// Remove from inside CreateBrowserSync, before it returns a browser to the
// owner. A queued zoom makes an accidental dereference of self.client visible.
class RemoveDuringCreation final : public ElectrobunClient {
public:
  RemoveDuringCreation()
      : ElectrobunClient(72, nullptr, nullptr, nullptr, nullptr, nullptr, true) {}

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    ElectrobunClient::OnAfterCreated(browser);
    CEFWebViewImpl *view = (CEFWebViewImpl *)globalAbstractViews[@72];
    assert(view && !view.browser && view.requestedPageZoom == 1.5);
    browserId = browser->GetIdentifier();
    webviewRemove(view);
    assert(!view.client && !view.browser && view.isRemoved);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    assert(browser->GetIdentifier() == browserId && !assetsForBrowser(browserId));
    ElectrobunClient::OnBeforeClose(browser);
    closed = true;
    dispatch_group_leave(resourceProbes);
  }

  int browserId = 0;
  bool closed = false;
};

// Opt-in window-server probe. Only the two synthetic windows are ordered.
// The cover stays in front throughout capture, including a same-URL reload.
namespace viewport {
static constexpr uint32_t viewID = 78;
static constexpr const char *url = "views://fixture/viewport.html";
static NSWindow *target, *cover;
static CEFWebViewImpl *page;
static uint64_t first, second;
static std::atomic<unsigned> deliveries, pdfDeliveries;
static unsigned stage;

static void done(uint64_t token, uint32_t status, const uint8_t *data, uint32_t length) {
  @autoreleasepool {
    assert(token == deliveries.load() + 1);
    if (token == 1 || token == 3) {
      assert(status == 0 && data && length > 8 && !memcmp(data, "\x89PNG\r\n\x1a\n", 8));
      NSData *bytes = [NSData dataWithBytes:data length:length];
      dispatch_async(dispatch_get_main_queue(), ^{
        assert(target.isVisible && cover.isVisible && cover.parentWindow == target);
        assert(NSContainsRect(cover.frame, target.frame));
        NSBitmapImageRep *image = [NSBitmapImageRep imageRepWithData:bytes];
        assert(image.pixelsWide >= 160 && image.pixelsHigh >= 100);
        NSColor *pixel = [[image colorAtX:image.pixelsWide / 2 y:image.pixelsHigh / 2]
            colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        assert(pixel && pixel.greenComponent < .2); // The cover is green.
        if (token == 1) assert(pixel.redComponent > .8 && pixel.blueComponent < .2);
        else assert(pixel.blueComponent > .8 && pixel.redComponent < .2);
        ++deliveries;
      });
    } else {
      assert(status == 3 && !data && !length);
      ++deliveries;
    }
  }
}

static uint32_t capture(uint64_t token, uint64_t ticket) {
  return electrobunNativeStartWebviewOutputForDocument(viewID, ticket, 4, nullptr, token, done);
}

static void pdfDone(uint64_t token, uint32_t status, const uint8_t *data, uint32_t length) {
  // The callback borrows the bytes. Check both pages before returning.
  assert(token == 6 + pdfDeliveries.load());
  if (token == 6) {
    assert(status == 0 && cef_pdf_fixture::check(data, length));
  } else {
    assert(token == 7 && status == 3 && !data && !length);
  }
  ++pdfDeliveries;
}

static uint32_t pdf(uint64_t token, uint64_t ticket) {
  return electrobunNativeStartWebviewOutputForDocument(
      viewID, ticket, 2, &cef_pdf_fixture::paper, token, pdfDone);
}

static void step() {
  uint64_t ticket = 0;
  uint32_t flags = 0;
  auto frame = !stage && page.browser && page.browser->IsValid()
      ? page.browser->GetMainFrame() : nullptr;
  if (!stage && frame && frame->IsValid() && frame->GetURL().ToString() == url &&
      !page.client->output.document(page.browser, &first)) {
    // The live document alone is insufficient while the window is unordered.
    flags = 4;
    ticket = first;
    assert(electrobunNativeWebviewOutputCapabilities(viewID, &flags) == 1 && !flags);
    assert(electrobunNativeGetWebviewOutputDocument(viewID, &ticket) == 1 && !ticket);
    assert(capture(9, 0) == 5 && capture(9, first) == 1);
    assert(pdf(9, 0) == 5 && pdf(9, first) == 1);
    [target orderFront:nil];
    assert(!electrobunNativeGetWebviewOutputDocument(viewID, &ticket) && ticket == first);
    assert(first && !electrobunNativeWebviewOutputCapabilities(viewID, &flags) &&
           flags == (2 | 4 | 16)); // PDF, viewport PNG and PDF page settings only.
    EBPageSettings settings{};
    assert(electrobunNativeStartWebviewOutput(viewID, 1, nullptr, 9, done) == 1);
    assert(electrobunNativeStartWebviewOutput(viewID, 4, &settings, 9, done) == 1);
    [page setHidden:YES];
    assert(electrobunNativeWebviewOutputCapabilities(viewID, &flags) == 1 && !flags);
    assert(electrobunNativeGetWebviewOutputDocument(viewID, &ticket) == 1 && !ticket);
    assert(capture(9, first) == 1);
    assert(pdf(9, first) == 1);
    [page setHidden:NO];
    assert(!electrobunNativeGetWebviewOutputDocument(viewID, &ticket) && ticket == first);
    stage = 1;
  } else if (stage == 1) {
    [target addChildWindow:cover ordered:NSWindowAbove];
    [cover orderWindow:NSWindowAbove relativeTo:target.windowNumber];
    stage = 2;
  } else if (stage == 2) {
    assert(!capture(1, first) && capture(9, first) == 8);
    assert(pdf(9, first) == 8);
    stage = 3;
  } else if (stage == 3 && deliveries == 1) {
    assert(!electrobunNativeStartWebviewOutput(viewID, 4, nullptr, 2, done));
    std::thread([] { electrobunNativeCancelWebviewOutput(2); }).join();
    assert(deliveries == 2);
    [page reload];
    stage = 4;
  } else if (stage == 4 && !electrobunNativeGetWebviewOutputDocument(viewID, &ticket) &&
             ticket != first) {
    assert(ticket && capture(9, first) == 3);
    assert(pdf(9, first) == 3);
    second = ticket;
    stage = 5;
  } else if (stage == 5) {
    assert(!capture(3, second));
    stage = 6;
  } else if (stage == 6 && deliveries == 3) {
    // Export the exact document that produced the blue PNG. Both kinds
    // share the view's single pending operation.
    assert(!pdf(6, second) && capture(9, second) == 8);
    stage = 7;
  } else if (stage == 7 && pdfDeliveries == 1) {
    assert(!electrobunNativeGetWebviewOutputDocument(viewID, &ticket) && ticket == second);
    assert(!electrobunNativeStartWebviewOutput(viewID, 2, nullptr, 7, pdfDone));
    std::thread([] { electrobunNativeCancelWebviewOutput(7); }).join();
    assert(pdfDeliveries == 2);
    assert(!capture(4, second));
    // Inject the UI callback before CEF can return the frame. Unlike the
    // real reload above, this also tests cancellation during navigation
    // without depending on which asynchronous operation finishes first.
    auto navigation = CefRequest::Create();
    navigation->SetURL(url);
    assert(!page.client->OnBeforeBrowse(page.browser, page.browser->GetMainFrame(),
                                        navigation, false, false));
    assert(deliveries == 4 && capture(9, second) == 3);
    assert(pdf(9, second) == 3);
    [page reload];
    stage = 8;
  } else if (stage == 8 && !electrobunNativeGetWebviewOutputDocument(viewID, &ticket)) {
    assert(ticket && ticket != second && !capture(5, ticket));
    WKWebViewImpl *replacement = [WKWebViewImpl new];
    replacement.webviewId = viewID;
    trackBrowserView(replacement);
    assert(deliveries == 5);
    // The uninitialized replacement now owns the ID, even before the old
    // CEF page is removed. Its predecessor's ticket cannot export a PDF.
    assert(pdf(9, ticket) == 8);
    webviewRemove(page);
    assert(globalAbstractViews[@(viewID)] == replacement);
    webviewRemove(replacement);
    assert(electrobunNativeGetWebviewOutputDocument(viewID, &ticket) == 6 && !ticket);
    assert(capture(9, second) == 6);
    assert(pdf(9, second) == 6);
    [target removeChildWindow:cover];
    [target orderOut:nil];
    [cover orderOut:nil];
    stage = 9;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      CefQuitMessageLoop();
    });
    return;
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                 dispatch_get_main_queue(), ^{ step(); });
}

static int run() {
  [NSApp finishLaunching];
  globalAbstractViews = [NSMutableDictionary new];
  webviewHTMLReady.store(true);
  useCEF = true;
  // The script creates a disposable fixture bundle. Keep the screen
  // color change on same-URL reload independent of the print-only pages.
  NSString *html = [NSString stringWithUTF8String:
      "<!doctype html><html><head><script>"
      "document.documentElement.style.background = sessionStorage.painted ? 'blue' : 'red';"
      "sessionStorage.painted = 'yes';"
      "</script></head><body>" EB_CEF_TEST_PRINT_PAGES "</body></html>"];
  NSString *path = [packagedResources() stringByAppendingPathComponent:@"app/views/fixture/viewport.html"];
  assert([html writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
  const NSRect bounds = NSMakeRect(0, 0, 160, 100);
  target = [[NSWindow alloc] initWithContentRect:bounds styleMask:NSWindowStyleMaskBorderless
                                         backing:NSBackingStoreBuffered defer:NO];
  target.contentView = [[ContainerView alloc] initWithFrame:bounds];
  [target center];
  cover = [[NSWindow alloc] initWithContentRect:target.frame styleMask:NSWindowStyleMaskBorderless
                                        backing:NSBackingStoreBuffered defer:NO];
  cover.backgroundColor = NSColor.greenColor;
  cover.opaque = YES;
  page = (CEFWebViewImpl *)initWebview(viewID, target, "cef", url, 0, 0, 160, 100, false, "",
      nullptr, nullptr, nullptr, nullptr, nullptr, "", "", "", false, true);
  assert(page);
  dispatch_async(dispatch_get_main_queue(), ^{ step(); });
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    fprintf(stderr, "CEF viewport timeout at stage %u\n", stage);
    abort();
  });
  CefRunMessageLoop();
  assert(stage == 9 && deliveries == 5 && pdfDeliveries == 2);
  page = nil;
  cover = target = nil;
  CefShutdown();
  puts("PASS macOS CEF viewport, occlusion, same-URL reload, cancellation and replacement");
  puts("PASS macOS CEF two-page PDF, custom paper, document guard and cancellation");
  return 0;
}
} // namespace viewport

int main(int argc, char **argv) {
  @autoreleasepool {
    g_electrobunIdentifier = std::string("dev.electrobun.asset-probe.") + NSUUID.UUID.UUIDString.UTF8String;
    g_electrobunChannel = "test";
    auto appData = std::make_shared<MacCEFAssets>(75, false, true, nullptr);
    g_electrobunIdentifier.clear();
    g_electrobunChannel.clear();
    [ElectrobunNSApplication sharedApplication];
    const char *output = getenv("ELECTROBUN_CEF_OUTPUT_TEST");
    const bool viewportTest = output && !strcmp(output, "1");
    [NSApp setActivationPolicy:(viewportTest ? NSApplicationActivationPolicyAccessory
                                            : NSApplicationActivationPolicyProhibited)];
    CefSettings settings;
    assert(!macCefSandboxEnabled("{}"));
    assert(!macCefSandboxEnabled(R"({"chromiumFlags":{"no-sandbox":"false"}})"));
    assert(!macCefSandboxEnabled(R"({"chromiumFlags":{"no-sandbox":true}})"));
    settings.no_sandbox = !macCefSandboxEnabled(
        getenv("ELECTROBUN_CEF_SANDBOX_TEST") ? R"({"chromiumFlags":{"no-sandbox":false}})" : "{}");
    settings.windowless_rendering_enabled = true;
    NSString *container = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
    CefString(&settings.root_cache_path) =
        electrobun::buildAppDataPath(container.UTF8String, "fixture", "dev", electrobun::cefWorkerPrefix() + "CEF");
    CefString(&settings.browser_subprocess_path) = [container stringByAppendingPathComponent:
        @"Frameworks/Fixture Helper.app/Contents/MacOS/Fixture Helper"].UTF8String;
    CefString(&settings.framework_dir_path) = [container stringByAppendingPathComponent:
        @"Frameworks/Chromium Embedded Framework.framework"].UTF8String;
    CefString(&settings.main_bundle_path) = NSBundle.mainBundle.bundlePath.UTF8String;
    CefMainArgs args(argc, argv);
    g_app = new ElectrobunApp();
    if (!CefInitialize(args, settings, g_app, nullptr)) return 2;
    if (viewportTest) return viewport::run();
    const char *bench = getenv("ELECTROBUN_CEF_ASSET_BENCH");
    const bool benchmark = bench && !strcmp(bench, "1");
    fixtureAssets = std::make_shared<MacCEFAssets>(70, true, false, nullptr);
    checkWorkerAssets(benchmark, appData);
    if (benchmark) return runAssetBenchmark();
    setWebviewHTMLContent(6, "ignored before startup");
    assert(!getWebviewHTMLContent(6));
    globalAbstractViews = [NSMutableDictionary new];
    checkMixedContainerIDs();
    resourceProbes = dispatch_group_create();
    dispatch_group_enter(resourceProbes); // cubeLifecycle::finished
    cubeLifecycle::run();
    // Use two windows with the same numeric view ID. Exercise the real
    // registries before deferred attachment, without requiring a Metal device.
    NSRect gpuBounds = NSMakeRect(0, 0, 64, 64);
    NSWindow *gpuWindow = [[NSWindow alloc] initWithContentRect:gpuBounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    gpuWindow.contentView = [[ContainerView alloc] initWithFrame:gpuBounds];
    auto gpu = initWGPUView(6, gpuWindow, 0, 0, 64, 64, false, false, false);
    webviewHTMLReady.store(true); // This fixture initializes without startEventLoop.
    setWebviewHTMLContent(6, "preloaded");
    useCEF = true;
    NSRect bounds = NSMakeRect(0, 0, 320, 200);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = [[ContainerView alloc] initWithFrame:bounds];
    NSWindow *closingWindow = [[NSWindow alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    ContainerView *closingContainer = [[ContainerView alloc] initWithFrame:bounds];
    closingWindow.contentView = closingContainer;
    // The caller denies views. A second creator on another thread cannot
    // re-enable them before the native call consumes this grant.
    setNextWebviewAllowedProtocols(false, false);
    std::thread([] { setNextWebviewAllowedProtocols(true, false); }).join();
    CEFWebViewImpl *closing = (CEFWebViewImpl *)initWebview(
        72, closingWindow, "cef", "", 0, 0, 320, 200, false, "", nullptr, nullptr,
        nullptr, nullptr, nullptr, "", "", "", false, true);
    assert(closing && !closing.resourceEligible);
    CefRefPtr<RemoveDuringCreation> probe = new RemoveDuringCreation();
    dispatch_group_enter(resourceProbes); // RemoveDuringCreation::OnBeforeClose
    closing.client = probe;
    webviewSetPageZoom(closing, 1.5);

    // No setter on this thread. The prior denial has expired and the other
    // thread's appdata grant must not prevent installation on this browser.
    std::thread([] { setNextWebviewAllowedProtocols(true, true); }).join();
    auto view = initWebview(6, window, "cef", "", 0, 0, 320, 200, false, "", nullptr,
                            nullptr, listener, nullptr, nullptr, "", "", "", true, true);
    const char *preloaded = getWebviewHTMLContent(6);
    assert(electrobunNativeSetFileDrop((__bridge void *)gpu, 6, 0, nullptr) == 0);
    assert(electrobunNativeSetFileDrop((__bridge void *)view, 6, 0, nullptr) == 6);
    // A pending GPU removal may finish after its ID has been reassigned.
    auto replacement = initWGPUView(6, gpuWindow, 0, 0, 64, 64, false, false, false);
    wgpuViewRemove(gpu);
    assert(electrobunNativeSetFileDrop((__bridge void *)gpu, 6, 0, nullptr) == 6);
    assert(electrobunNativeSetFileDrop((__bridge void *)replacement, 6, 0, nullptr) == 0);
    wgpuViewRemove(replacement);
    assert(electrobunNativeSetFileDrop((__bridge void *)replacement, 6, 0, nullptr) == 6);
    assert(globalAbstractViews[@6] == view);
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
    dispatch_group_enter(resourceProbes); // complete range, iframe and reload responses
    [view loadURL:"views://fixture/index.html"];

    NSWindow *rootWindow = [[NSWindow alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    rootWindow.contentView = [[ContainerView alloc] initWithFrame:bounds];
    dispatch_group_enter(resourceProbes); // rootListener
    auto rootView = initWebview(74, rootWindow, "cef", "views://fixture/marker.html",
        0, 0, 320, 200, false, "", nullptr, nullptr, rootListener, nullptr, nullptr,
        "", "views://fixture/marker.js", "", true, true);
    NSString *original = NSFileManager.defaultManager.currentDirectoryPath;
    NSString *alternate = [container stringByAppendingPathComponent:@"alternate/MacOS"];
    assert([NSFileManager.defaultManager changeCurrentDirectoryPath:alternate]);
    dispatch_group_async(resourceProbes, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      @autoreleasepool { checkInlineHTML(); }
      checkedHTML.store(true);
    });
    __block bool completed = false;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      if (completed) return;
      fprintf(stderr, "CEF resource timeout: responses=%u commits=%u opens=%u closes=%u "
                      "root=%d html=%d cube=%d\n",
              responses, commits, opens.load(), closes.load(), checkedRoot.load(),
              checkedHTML.load(), cubeLifecycle::finished);
      abort();
    });
    dispatch_group_notify(resourceProbes, dispatch_get_main_queue(), ^{
      completed = true;
      assert([NSFileManager.defaultManager changeCurrentDirectoryPath:original]);
      assert(cubeLifecycle::finished);
      assert(checkedRoot.load() && rootWindow.contentView);
      uint32_t flags = 42;
      assert(electrobunNativeWebviewOutputCapabilities(74, &flags) == 1 && !flags); // OSR
      assert(electrobunNativeStartWebviewOutput(74, 2, &cef_pdf_fixture::paper, 9, viewport::pdfDone) == 1);
      webviewRemove(rootView);
      assert(probe->closed && !assetsForBrowser(probe->browserId));
      assert(!closing.client && !closing.browser && !closing.nsView && !globalAbstractViews[@72]);
      assert(!closingContainer.abstractViews.count && !closingWindow.contentView.subviews.count);
      assert(checkedHTML.load() && webviewHTML.snapshot(6));
      webviewRemove(view);
      assert(!getWebviewHTMLContent(6));
      assert([response isEqualToData:[@"retire with view" dataUsingEncoding:NSUTF8StringEncoding]]);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        CefQuitMessageLoop();
      });
    });
    CefRunMessageLoop();
    CefShutdown();
    return responses == 7 && opens == 1 && closes == 1 ? 0 : 3;
  }
}
