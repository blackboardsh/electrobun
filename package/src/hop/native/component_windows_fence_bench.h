// Offscreen D3D12 submission benchmark, built by component_windows_test.cpp.
// From package/src/hop/native with Zig and naga-cli 30.0.2 on PATH:
//   python component_windows_shader.py out
//   zig c++ -std=c++17 -Os -fno-exceptions -fno-rtti -fno-threadsafe-statics -nostdinc++ -nostdlib++ -UNDEBUG -DHOP_SPARK_RUNNER -DHOP_TEST_WARP -DHOP_TEST_D3D_FENCE -Iout component_windows_test.cpp -luser32 -lgdi32 -o out/fence.exe
//   out/fence.exe warp
//   out/fence.exe hardware
// Exit 77 means hardware was explicitly requested and unavailable. Never
// compare timings across adapters. No swapchain, display or vsync is timed.

static UINT64 ticks() {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return now.QuadPart;
}

// Check a sample only after draining the measured batch. Readback and
// allocator reset here are deliberately outside all reported durations.
static void checkPixel(WindowsUI &ui, ID3D12Resource *color, ID3D12Resource *readback,
                       unsigned x, unsigned channel, int expected) {
    auto &gpu = ui.gpu;
    assert(!ui.framePending && gpu.fence->GetCompletedValue() == gpu.serial);
    assert(SUCCEEDED(gpu.allocator->Reset()));
    assert(SUCCEEDED(gpu.cmd->Reset(gpu.allocator, nullptr)));
    transition(gpu.cmd, color, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_COPY_SOURCE);
    D3D12_TEXTURE_COPY_LOCATION src = {}, dst = {};
    src.pResource = color;
    dst.pResource = readback;
    dst.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    dst.PlacedFootprint.Footprint = {Surface::format, 1, 1, 1, 256};
    D3D12_BOX box = {x, 8, 0, x+1, 9, 1};
    gpu.cmd->CopyTextureRegion(&dst, 0, 0, 0, &src, &box);
    transition(gpu.cmd, color, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_PRESENT);
    assert(SUCCEEDED(gpu.cmd->Close()));
    ID3D12CommandList *lists[] = {gpu.cmd};
    gpu.queue->ExecuteCommandLists(1, lists);
    assert(gpu.sync());
    D3D12_RANGE reads = {0,4}, writes = {};
    void *mapped = nullptr;
    assert(SUCCEEDED(readback->Map(0, &reads, &mapped)));
    auto rgba = static_cast<const uint8_t *>(mapped);
    for (unsigned i = 0; i < 3; ++i)
        assert(abs(int(rgba[i]) - (i == channel ? expected : 0)) <= 1);
    assert(rgba[3] == 255);
    readback->Unmap(0, &writes);
}

// Generate a small moving UI. The edit workload also replaces a texture
// under one id, changes a coverage glyph and alternates a full opacity layer.
// The borrowed data goes out of scope immediately after submit.
static void drawSample(WindowsUI &ui, ID3D12Resource *color, unsigned w, unsigned h,
                       unsigned frame, bool edits) {
    constexpr unsigned image = 129;
    float p[image+3][56] = {};
    auto rect = [&](unsigned i, unsigned x, unsigned y, unsigned width, unsigned height) {
        auto &r = p[i];
        r[0] = r[4] = float(x);
        r[1] = r[5] = float(y);
        r[2] = r[6] = float(width);
        r[3] = r[7] = float(height);
        r[42] = float(w);
        r[43] = float(h);
        r[15] = r[28] = r[32] = r[35] = r[54] = r[55] = 1;
    };
    rect(0, 0, 0, w, h);
    for (unsigned i = 1; i < image; ++i) {
        rect(i, (31*i+frame)%(w-28), 24+(5*i+frame)%(h-32), 28, 4);
        p[i][13] = 0.75f;
    }
    rect(image, 0, 0, 16, 16);
    uint8_t texel[4] = {0,0,0,255};
    texel[frame%2] = 255;
    const uintptr_t pictures[][6] = {{image,7,frame+1,1,1,(uintptr_t)texel}};
    const uint32_t layers[][2] = {{image,1},{image+2,0}};
    const bool layer = edits && (frame & 4);
    Frame batch = {};
    unsigned count = image+1;
    if (edits) {
        uint8_t mask = frame%2 ? 160 : 96;
        componentNativeAtlas(&ui, 0, 4, 7, 1, 1, &mask);
        assert(!componentNativeSoftware(&ui));
        p[image][38] = 6;
        batch.images = pictures;
        batch.imageCount = 1;
        rect(count, 16, 0, 16, 16);
        auto &glyph = p[count++];
        glyph[38] = 4;
        glyph[14] = 1;
        glyph[52] = 4.5f/1024;
        glyph[53] = 7.5f/1024;
        glyph[54] = glyph[55] = 0;
        if (layer) {
            rect(count, 0, 0, w, h);
            p[count][38] = 7;
            p[count++][28] = 0.5f;
            batch.layers = layers;
            batch.layerCount = 2;
        }
    } else {
        p[image][12] = 1;
    }
    const size_t len = count*sizeof(p[0]);
    assert(ui.prepare(batch, w, h, len));
    assert(ui.submit(color, batch, w, h, 1, p, len, [] { return S_OK; }));
}

static void benchmarkFence(WindowsUI &ui, const DXGI_ADAPTER_DESC1 &adapter, bool hardware,
                           ID3D12Resource *small, ID3D12Resource *readback) {
    auto &gpu = ui.gpu;
    constexpr unsigned w = 960, h = 540, samples = 96;
    ID3D12Resource *color = nullptr;
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    auto desc = small->GetDesc();
    desc.Width = w;
    desc.Height = h;
    assert(SUCCEEDED(gpu.dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc,
        D3D12_RESOURCE_STATE_PRESENT, nullptr, IID_PPV_ARGS(&color))));
    LARGE_INTEGER frequency;
    QueryPerformanceFrequency(&frequency);
    const double us = 1e6 / double(frequency.QuadPart);
    const char *modes[] = {"rects", "edits", "paced-edits"};
    for (unsigned mode = 0; mode < 3; ++mode) {
        const bool edits = mode != 0;
        for (unsigned i = 0; i < 12; ++i) drawSample(ui, color, w, h, i, edits);
        assert(ui.finishFrame());
        gpu.waitTicks = gpu.waitCalls = 0;
        UINT64 times[samples], gap = 0;
        const auto start = ticks();
        for (unsigned i = 0; i < samples; ++i) {
            const auto begin = ticks();
            drawSample(ui, color, w, h, i, edits);
            times[i] = ticks()-begin;
            // Model time spent away from the presenter between UI callbacks.
            // Record the actual gap without changing Windows timer resolution.
            if (mode == 2 && i+1 < samples) {
                const auto idle = ticks();
                Sleep(8);
                gap += ticks()-idle;
            }
        }
        const auto submitted = ticks();
        assert(ui.finishFrame());
        const auto done = ticks(), waits = gpu.waitCalls, blocked = gpu.waitTicks;
        for (const auto &entry : ui.images) assert(!entry.bitmap.staging);
        checkPixel(ui, color, readback, 8, edits ? 1 : 0, edits ? 128 : 255);
        if (edits) checkPixel(ui, color, readback, 24, 2, 80);
        qsort(times, samples, sizeof(UINT64), [](const void *a, const void *b) {
            auto x = *static_cast<const UINT64 *>(a), y = *static_cast<const UINT64 *>(b);
            return (x>y)-(x<y);
        });
        printf("{\"benchmark\":\"spark-d3d12-fence\",\"adapter\":\"%s\",\"vendor\":%u,\"device\":%u,"
               "\"workload\":\"%s\",\"frames\":%u,\"submit_p50_us\":%.3f,\"submit_p95_us\":%.3f,"
               "\"waits\":%llu,\"wait_us\":%.3f,\"drain_us\":%.3f,\"gap_us\":%.3f,\"total_us\":%.3f}\n",
               hardware ? "hardware" : "warp", adapter.VendorId, adapter.DeviceId,
               modes[mode], samples, times[samples/2]*us, times[samples*95/100]*us,
               (unsigned long long)waits, blocked*us, (done-submitted)*us, gap*us, (done-start)*us);
    }
    // Replace a large target and its image/layer bindings with a small one,
    // then tear down with a submitted frame. Keep the borrowed targets and
    // a fence reference alive to check completion after device cleanup.
    drawSample(ui, color, w, h, 6, true);
    drawSample(ui, small, 64, 64, 7, true);
    assert(ui.finishFrame());
    checkPixel(ui, small, readback, 8, 1, 128);
    drawSample(ui, small, 64, 64, 8, true);
    auto fence = gpu.fence;
    fence->AddRef();
    const auto last = gpu.serial;
    ui.disableGPU();
    assert(fence->GetCompletedValue() == last);
    drop(fence);
    drop(color);
}
