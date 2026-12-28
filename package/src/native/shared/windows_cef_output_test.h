#pragma once

#include "webview_output.h"
#include "cef_output_pdf_fixture.h"
#include <wincodec.h>
#include <wrl.h>
#include <limits>
#include <memory>
#include <new>

// Used only by the staged DLL probe with an isolated, synthetic views:// page.
namespace outputTest {
using Microsoft::WRL::ComPtr;
constexpr uint32_t id = 73;
constexpr char url[] = "views://resource/output.html";
constexpr unsigned expectedCalls = 8;
static std::atomic<unsigned> starts{0}, loads{0}, calls{0};
static void navigation(uint32_t view, uint32_t phase, const char* page, int32_t, const char*) {
    if (view != id || !page || std::strcmp(page, url)) return;
    if (phase == 1) ++starts;
    if (phase == 4) ++loads;
}

struct Reply {
    std::atomic<bool> ready{false};
    uint64_t token = 0;
    uint32_t status = 0, length = 0;
    DWORD thread = 0;
    unsigned startsAtCompletion = 0;
    bool hasPayload = false;
    std::unique_ptr<uint8_t[]> data;
};
static Reply replies[expectedCalls];

static void done(uint64_t token, uint32_t status, const uint8_t* bytes, uint32_t length) {
    const auto started = starts.load();
    const unsigned index = calls.fetch_add(1);
    if (index >= expectedCalls) return;
    auto& result = replies[index];
    result.startsAtCompletion = started;
    result.token = token;
    result.status = status;
    result.thread = GetCurrentThreadId();
    result.hasPayload = bytes != nullptr;
    result.length = length;
    if (bytes && length && length <= (32u << 20)) {
        result.data.reset(new (std::nothrow) uint8_t[length]);
        if (result.data) std::memcpy(result.data.get(), bytes, length);
    }
    result.ready = true;
}

static const Reply& completion(unsigned token) {
    auto& reply = replies[token - 1];
    until([&] { return reply.ready.load(); }, "CEF output did not complete");
    std::fprintf(stderr, "CEF output token=%llu status=%u bytes=%u\n",
                 reply.token, reply.status, reply.length);
    require(reply.token == token && calls == token, "Unexpected CEF output callback");
    return reply;
}

static void cancelled(unsigned token, DWORD caller) {
    const auto& reply = completion(token);
    require(reply.status == 3 && !reply.hasPayload && !reply.length, "Cancelled output exposed bytes");
    require(reply.thread == caller, "CEF cancellation did not complete on caller");
}

// Decode on the harness worker. The native callback only borrows its bytes.
static void verifyPng(unsigned token, RECT bounds, DWORD ui) {
    const auto& reply = completion(token);
    require(!reply.status && reply.data && reply.thread != ui, "Expected CEF PNG completion off UI");
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICStream> stream;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> converter;
    winrt::check_hresult(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                          IID_PPV_ARGS(&factory)));
    winrt::check_hresult(factory->CreateStream(&stream));
    winrt::check_hresult(stream->InitializeFromMemory(reply.data.get(), reply.length));
    winrt::check_hresult(factory->CreateDecoderFromStream(stream.Get(), nullptr, WICDecodeMetadataCacheOnLoad, &decoder));
    GUID format{};
    winrt::check_hresult(decoder->GetContainerFormat(&format));
    require(IsEqualGUID(format, GUID_ContainerFormatPng), "CEF returned non-PNG bytes");
    winrt::check_hresult(decoder->GetFrame(0, &frame));
    UINT width = 0, height = 0;
    winrt::check_hresult(frame->GetSize(&width, &height));
    std::fprintf(stderr, "CEF viewport=%ldx%ld decoded=%ux%u\n", bounds.right, bounds.bottom, width, height);
    require(width == UINT(bounds.right) && height == UINT(bounds.bottom), "Capture must match child viewport");
    winrt::check_hresult(factory->CreateFormatConverter(&converter));
    winrt::check_hresult(converter->Initialize(frame.Get(), GUID_WICPixelFormat32bppBGRA,
        WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom));
    for (int y = 1; y <= 3; ++y) {
        WICRect point{int(width) / 2, int(height) * y / 4, 1, 1};
        BYTE pixel[4]{};
        winrt::check_hresult(converter->CopyPixels(&point, 4, 4, pixel));
        require(pixel[0] == 30 && pixel[1] == 35 && pixel[2] == 152 && pixel[3] == 255,
                "Expected synthetic page pixels beneath the black cover");
    }
}

using Capabilities = uint32_t(*)(uint32_t, uint32_t*);
using Start = uint32_t(*)(uint32_t, uint32_t, const EBPageSettings*, uint64_t, EBWebviewOutputDone);
static void unavailable(HMODULE module, uint32_t view) {
    auto caps = symbol<Capabilities>(module, "electrobunNativeWebviewOutputCapabilities");
    uint32_t flags = 99;
    require(caps(view, &flags) == 1 && !flags, "Hidden or OSR view advertised output");
    auto start = symbol<Start>(module, "electrobunNativeStartWebviewOutput");
    require(start(view, 4, nullptr, 9, done) == 1 && !calls, "Hidden or OSR view accepted a capture");
    require(start(view, 2, &cef_pdf_fixture::paper, 9, done) == 1 && !calls, "Hidden or OSR view accepted PDF");
}

using Document = uint32_t(*)(uint32_t, uint64_t*);
using Guarded = uint32_t(*)(uint32_t, uint64_t, uint32_t, const EBPageSettings*, uint64_t, EBWebviewOutputDone);
static void onUI(HMODULE module, std::function<void()> fn) {
    auto run = symbol<void(*)(void(*)(void*), void*)>(module, "uiRunOnMainThread");
    run([](void* p) { (*static_cast<std::function<void()>*>(p))(); }, &fn);
}

static uint64_t check(HMODULE module, void* view, HWND child) {
    auto caps = symbol<Capabilities>(module, "electrobunNativeWebviewOutputCapabilities");
    auto document = symbol<Document>(module, "electrobunNativeGetWebviewOutputDocument");
    auto start = symbol<Start>(module, "electrobunNativeStartWebviewOutput");
    auto guarded = symbol<Guarded>(module, "electrobunNativeStartWebviewOutputForDocument");
    auto cancel = symbol<void(*)(uint64_t)>(module, "electrobunNativeCancelWebviewOutput");
    auto reload = symbol<void(*)(void*)>(module, "webviewReload");
    auto remove = symbol<void(*)(void*)>(module, "webviewRemove");
    uint32_t flags = 0;
    uint64_t first = 0, second = 0;
    until([&] { return loads >= 1 && !document(id, &first) && first; }, "No stable CEF document");
    require(!caps(id, &flags) && flags == 22, "Expected viewport PNG and PDF with page settings");
    using cef_pdf_fixture::paper;
    require(start(id, 1, nullptr, 9, done) == 1 && start(id, 4, &paper, 9, done) == 1 &&
            guarded(id, 0, 4, nullptr, 9, done) == 5 && guarded(id, 0, 2, &paper, 9, done) == 5,
            "CEF accepted PNG settings, direct print or zero ticket");
    for (const EBPageSettings invalid : {
            EBPageSettings{35, 576}, EBPageSettings{432, 14401},
            EBPageSettings{432, 576, -1}, EBPageSettings{432, 576, 0, 216, 0, 215.5},
            EBPageSettings{432, 576, std::numeric_limits<double>::quiet_NaN()}}) {
        require(start(id, 2, &invalid, 9, done) == 5 && !calls, "Invalid CEF PDF settings accepted");
    }

    HWND cover = nullptr;
    DWORD ui = 0;
    RECT bounds{};
    onUI(module, [&] {
        ui = GetCurrentThreadId();
        if (!GetClientRect(child, &bounds)) return;
        cover = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE | SS_BLACKRECT,
            0, 0, bounds.right, bounds.bottom, GetParent(child), nullptr, GetModuleHandleW(nullptr), nullptr);
        if (cover) {
            SetWindowPos(cover, HWND_TOP, 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE);
            UpdateWindow(cover);
        }
    });
    require(cover && IsWindowVisible(cover) && GetTopWindow(GetParent(child)) == cover, "Cover CEF with a real sibling");
    uint32_t firstStart = 9, busy = 9, pdfBusy = 9;
    onUI(module, [&] {
        firstStart = guarded(id, first, 4, nullptr, 1, done);
        busy = start(id, 4, nullptr, 9, done);
        pdfBusy = start(id, 2, &paper, 9, done);
    });
    require(!firstStart && busy == 8 && pdfBusy == 8, "Expected one in-flight CEF capture");
    verifyPng(1, bounds, ui);

    // Hold the UI turn until the SDK thread cancels, so a fast renderer
    // cannot win the race by delivering its DevTools result first.
    const auto checkCancellation = [&](uint32_t kind, unsigned token) {
        uint32_t status = 9;
        DWORD caller = 0;
        onUI(module, [&] {
            status = start(id, kind, nullptr, token, done);
            std::thread sdk([&] {
                caller = GetCurrentThreadId();
                cancel(token);
            });
            sdk.join();
        });
        require(!status, "Start cancellable CEF output with default settings");
        cancelled(token, caller);
        cancel(token);
    };
    checkCancellation(4, 2);
    reload(view);
    until([&] { return loads >= 2 && !document(id, &second) && second && second != first; },
          "Same-URL CEF reload did not replace the ticket");
    require(guarded(id, first, 4, nullptr, 9, done) == 3 && guarded(id, first, 2, &paper, 9, done) == 3 &&
            calls == 2, "Stale CEF ticket accepted");
    require(!guarded(id, second, 4, nullptr, 3, done), "Capture replacement document");
    verifyPng(3, bounds, ui);
    // Keep start and reload in one UI turn. CEF may defer OnBeforeBrowse,
    // so record the actual navigation boundary instead of assuming reload()
    // is synchronous. A result delivered before navigation is not evidence
    // of cancellation. A PNG delivered after navigation is always a failure.
    const auto before = starts.load();
    uint32_t navigationStart = 9;
    bool pending = false, synchronous = false;
    onUI(module, [&] {
        navigationStart = guarded(id, second, 4, nullptr, 4, done);
        pending = calls.load() == 3;
        reload(view);
        synchronous = starts.load() != before;
    });
    require(!navigationStart && pending, "Expected pending capture at same-URL navigation request");
    uint64_t third = 0;
    until([&] { return starts > before && loads >= 3 && !document(id, &third) && third && third != second; },
          "Navigation failed to replace CEF output ticket");
    until([] { return replies[3].ready.load(); }, "Navigation left output pending");
    const auto& reply = replies[3];
    std::fprintf(stderr, "CEF output reload synchronous=%d starts=%u atDelivery=%u status=%u\n",
                 int(synchronous), before, reply.startsAtCompletion, reply.status);
    if (reply.status == 3) {
        // The UI handler invalidates the old document before emitting started.
        require(reply.startsAtCompletion == before, "CEF cancelled too late to protect the navigation boundary");
        cancelled(4, ui);
        std::puts("PASS: CEF navigation cancelled in-flight viewport capture");
    } else {
        require(reply.startsAtCompletion == before, "Old PNG published after navigation");
        verifyPng(4, bounds, ui);
        std::puts("DIAGNOSTIC: CEF completed capture before navigation started");
    }
    require(guarded(id, second, 4, nullptr, 9, done) == 3 && calls == 4, "Reload reused CEF document");

    uint32_t pdfStart = 9, pngBusy = 9;
    onUI(module, [&] {
        pdfStart = guarded(id, third, 2, &paper, 5, done);
        pngBusy = start(id, 4, nullptr, 9, done);
    });
    require(!pdfStart && pngBusy == 8, "Expected exclusive PDF output on replacement document");
    const auto& pdf = completion(5);
    require(!pdf.status && pdf.thread != ui && cef_pdf_fixture::check(pdf.data.get(), pdf.length),
            "Expected off-UI PDF with two custom-size pages and both links");
    checkCancellation(2, 6);
    std::puts("PASS: CEF two-page PDF, page settings and cancellation");

    uint32_t removeStart = 9;
    onUI(module, [&] {
        DestroyWindow(cover);
        removeStart = guarded(id, third, 4, nullptr, 7, done);
        remove(view);
    });
    require(!removeStart, "Start capture before view removal");
    cancelled(7, ui);
    require(document(id, &second) == 6 && !second && guarded(id, third, 4, nullptr, 9, done) == 6 &&
            guarded(id, third, 2, &paper, 9, done) == 6,
            "Removed CEF view still accepts output");
    return third;
}

template<class Init>
static void checkParentClose(HMODULE module, Init init, uint64_t retired) {
    // A STATIC test parent does not run the wrapper's WM_DESTROY cleanup.
    // Use a real Electrobun owner and reuse the retired view id.
    using Create = HWND(*)(uint32_t, double, double, double, double, uint32_t, const char*, bool,
        double, double, WindowCloseHandler, WindowMoveHandler, WindowResizeHandler,
        WindowFocusHandler, WindowBlurHandler, WindowKeyHandler, WindowShouldCloseHandler);
    auto create = symbol<Create>(module, "createWindowWithFrameAndStyleFromWorker");
    auto document = symbol<Document>(module, "electrobunNativeGetWebviewOutputDocument");
    auto guarded = symbol<Guarded>(module, "electrobunNativeStartWebviewOutputForDocument");
    const HWND parent = create(74, 0, 0, 320, 240, 0, "default", false, 0, 0,
        nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
    require(parent && SetWindowPos(parent, nullptr, 0, 0, 0, 0, SWP_SHOWWINDOW | SWP_NOACTIVATE |
            SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER), "Show real CEF output owner");
    const auto previousLoads = loads.load();
    require(init(id, parent, "cef", url, 0, 0, 128, 96, false, "", nullptr, nullptr, nullptr, nullptr,
                 nullptr, "", "", "", false, true) != nullptr, "Create replacement CEF output view");
    uint64_t ticket = 0;
    until([&] { return loads > previousLoads && !document(id, &ticket) && ticket; },
          "No stable CEF document in replacement owner");
    require(ticket != retired && guarded(id, retired, 4, nullptr, 9, done) == 3 &&
            guarded(id, retired, 2, &cef_pdf_fixture::paper, 9, done) == 3 && calls == 7,
            "Reused view id accepted old output ticket");
    uint32_t status = 9;
    DWORD ui = 0;
    bool closed = false;
    onUI(module, [&] {
        ui = GetCurrentThreadId();
        status = guarded(id, ticket, 4, nullptr, 8, done);
        const bool pending = calls.load() == 7;
        SendMessageW(parent, WM_CLOSE, 0, 0);
        closed = pending && !IsWindow(parent) && replies[7].ready.load();
    });
    require(!status && closed, "Parent teardown did not settle pending CEF output synchronously");
    cancelled(8, ui);
    require(guarded(id, ticket, 4, nullptr, 9, done) == 6 && document(id, &ticket) == 6 && !ticket,
            "Closed parent retained CEF output handle");
    std::puts("PASS: CEF parent close cancelled pending viewport capture");
}
} // namespace outputTest
