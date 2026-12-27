// Portable C++17 tests. On Windows include GDI damage tests on a memory DC:
//   zig c++ -std=c++17 component_windows_test.cpp -luser32 -lgdi32 -o test.exe
// Optionally test actual HLSL and D3D12 recording offscreen with WARP:
//   python component_windows_shader.py out
//   zig c++ -std=c++17 -DHOP_TEST_WARP -Iout component_windows_test.cpp -luser32 -lgdi32 -o out/test.exe
#include "component_windows_frame.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdio.h>
using namespace component_windows;

static void composition() {
    // Same black background and red image nested in two half-opacity layers
    // as the Metal pixel test. Verify the exact target and texture sequence.
    const unsigned char red[] = {255,0,0,255};
    const uintptr_t images[][6] = {{1,1,1,1,1,(uintptr_t)red}};
    const uint32_t layers[][2] = {{1,1},{1,1},{2,0},{3,0}};
    Frame f{images,1,layers,4,0,0};
    assert(f.validate(64,64,4*primitiveBytes));
    assert(f.peak == 2);
    unsigned depth = 0, next = 0, target[3] = {};
    f.encode([&](unsigned first, unsigned count, Texture kind, size_t index) {
        assert(first == next++ && count == 1);
        if (kind == Texture::image) {
            assert(depth == 2 && index == 0 && first == 1);
            target[depth] = *(const unsigned char *)images[index][5];
        } else if (kind == Texture::layer) {
            assert(depth == index && first == 3-depth);
            target[depth] = (target[depth+1]+1)/2;
        } else {
            assert(depth == 0 && first == 0);
        }
    }, [&](unsigned level, bool push) {
        assert(push ? level == depth+1 : level+1 == depth);
        if (push) target[level] = 0;
        depth = level;
    }, [] { assert(false); });
    assert(!depth && next == 4 && target[0] == 64);
}

static void batches() {
    const uintptr_t images[][6] = {{0,1,2,3,4,5},{3,1,2,3,4,5},{4,1,2,3,4,5}};
    const uint32_t layers[][2] = {{5,1},{5,0},{6,1},{8,0}};
    Frame f{images,3,layers,4,0,0};
    assert(f.validate(1024,768,10*primitiveBytes));
    unsigned total = 0, draws = 0, seenImages = 0, pops = 0, pushes = 0;
    f.encode([&](unsigned first, unsigned count, Texture kind, size_t index) {
        assert(first == total && count);
        if (kind == Texture::image) {
            assert(index == seenImages++ && count == 1 && first == images[index][0]);
        } else if (kind == Texture::layer) {
            assert(count == 1 && (first == 5 || first == 8) && index == 0);
        } else {
            assert((first == 1 && count == 2) || (first == 6 && count == 2) ||
                   (first == 9 && count == 1));
        }
        total += count;
        ++draws;
    }, [&](unsigned depth, bool push) {
        assert(depth == unsigned(push));
        if (push) ++pushes;
        else ++pops;
    }, [] { assert(false); });
    assert(draws == 8 && total == 10 && seenImages == 3 && pushes == 2 && pops == 2);
}

static void backdropPass() {
    uint32_t ops[][2] = {{2,2},{1,5},{63,60},{0x3f000000,1},{0x3f800000,0x3e800000}};
    Frame f{nullptr,0,ops,5,0,0};
    constexpr size_t n = 3 * primitiveBytes;
    assert(f.validate(64,64,n) && f.peak == 2 && f.backdrop.pairs == 1);
    unsigned drawn = 0, filters = 0;
    f.encode([&](unsigned first, unsigned count, Texture kind, size_t) {
        assert(first == drawn && kind == Texture::blank);
        drawn += count;
    }, [](auto...) { assert(false); }, [&] {
        assert(drawn == 2);
        auto &b = f.backdrop;
        assert(b.x == 1 && b.y == 5 && b.right == 63 && b.bottom == 60);
        b.axis(64,64,false);
        assert(b.parameters[4] == 1.f/64 && b.parameters[5] == 0);
        b.axis(64,64,true);
        assert(b.parameters[4] == 0 && b.parameters[5] == 1.f/64);
        assert(b.parameters[6] == 0.5f && b.parameters[7] == 1);
        assert(b.parameters[8] == 1 && b.parameters[9] == 0.25f);
        ++filters;
    });
    assert(drawn == 3 && filters == 1);
    for (unsigned i=1; i<5; ++i) {
        f.layerCount = i;
        assert(!f.validate(64,64,n));
    }
    f.layerCount = 5;
    assert(!f.validate(62,64,n)); // out of bounds
    assert(!f.validate(4097,4097,n)); // two targets exceed the budget
    ops[3][1] = 13;
    assert(!f.validate(64,64,n));
    ops[3][1] = 1;
    ops[4][0] = 0x7fc00000;
    assert(!f.validate(64,64,n)); // invalid offset
    ops[4][0] = 0x3f800000;
    ops[4][1] = 0x3f000000;
    assert(!f.validate(64,64,n)); // kernel not normalized
}

static void malformed() {
    constexpr size_t n = 4*primitiveBytes;
    Frame f{};
    assert(f.validate(1,1,0));
    f.encode([](auto...) { assert(false); }, [](auto...) { assert(false); }, [] { assert(false); });
    assert(!f.validate(1,1,n-1));
    assert(!f.validate(0,1,n));
    assert(!f.validate(1,16385,n));
    assert(!f.validate(1,1,SIZE_MAX));
    assert(inside(1023,1023,1,1,1024,1024));
    assert(!inside(UINT32_MAX,0,1,1,1024,1024));
    assert(!inside(0,0,1,0,1024,1024));
    assert(!inside(0,1,256,512,256,512));
    f.imageCount = 1;
    assert(!f.validate(1,1,n));
    uintptr_t images[][6] = {{2,1,1,1,1,1},{3,1,1,1,1,1}};
    f.images = images;
    f.imageCount = 2;
    assert(f.validate(1,1,n));
    const uintptr_t invalidIndices[] = {0,2,4,UINTPTR_MAX};
    for (uintptr_t invalid : invalidIndices) {
        images[1][0] = invalid;
        assert(!f.validate(1,1,n));
    }
    f.imageCount = 1;
    images[0][5] = 0;
    assert(!f.validate(1,1,n));
    images[0][5] = 1;
    images[0][3] = UINTPTR_MAX;
    assert(!f.validate(1,1,n));
    images[0][3] = 1;
    uint32_t ops[][2] = {{1,1},{2,0},{2,1},{3,0}};
    f.layers = ops;
    f.layerCount = 2;
    assert(!f.validate(1,1,n)); // image on a composite primitive
    f.imageCount = 0;
    assert(f.validate(1,1,n));
    assert(!f.validate(16384,16384,n)); // layer budget
    f.layerCount = 4;
    assert(!f.validate(1,1,n)); // reused composite
    f.layerCount = 1;
    assert(!f.validate(1,1,n)); // unmatched push
    ops[0][1] = 0;
    assert(!f.validate(1,1,n)); // unmatched pop
    ops[0][1] = 2;
    assert(!f.validate(1,1,n));
    uint32_t deep[18][2] = {};
    for (unsigned i = 0; i < 9; ++i) {
        deep[i][1] = 1;
        deep[i+9][0] = i;
    }
    f.layers = deep;
    f.layerCount = 18;
    assert(!f.validate(1,1,9*primitiveBytes));
    f.layers++;
    f.layerCount = 16;
    assert(f.validate(1,1,8*primitiveBytes) && f.peak == 8);
}

static void deadlines() {
    Deadlines q{};
    static bool seen[1024] = {};
    uint64_t start = uint64_t(UINT32_MAX)-10;
    for (unsigned i = 0; i < 1024; ++i)
        assert(q.add({start + (137*i)%101, i, [](uint64_t id) {
            assert(id < 1024 && !seen[id]);
            seen[id] = true;
        }}));
    assert(q.len == 1024 && q.jobs[0].due == start);
    uint64_t now = start;
    while (q.len) {
        Wake job = q.pop();
        assert(job.due >= now);
        now = job.due;
        job.call(job.ticket);
        if (q.len == 700) {
            assert(q.add({now-1, 0, nullptr}));
            assert(q.pop().due == now-1);
        }
    }
    for (bool mark : seen) assert(mark);
    assert(q.add({UINT64_MAX, 1, nullptr}));
    q.clear();
    assert(!q.len && !q.cap && !q.jobs);
}

#if defined(_WIN32) && defined(HOP_TEST_WARP)
#include "component_windows.cpp"
#ifdef HOP_TEST_D3D_FENCE
#include "component_windows_fence_bench.h"
#endif

static int offscreen(bool hardware) {
    assert(sizeof(source) > 1 && "Generate the HLSL with Naga before running the WARP test");
    auto dxgi = LoadLibraryExW(L"dxgi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    auto d3d = LoadLibraryExW(L"d3d12.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    auto compiler = LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    assert(dxgi && d3d && compiler);
    auto factoryFn = (decltype(&CreateDXGIFactory1))GetProcAddress(dxgi, "CreateDXGIFactory1");
    auto deviceFn = (decltype(&D3D12CreateDevice))GetProcAddress(d3d, "D3D12CreateDevice");
    assert(factoryFn && deviceFn);
    IDXGIFactory4 *factory = nullptr;
    IDXGIAdapter1 *adapter = nullptr;
    DXGI_ADAPTER_DESC1 info = {};
    WindowsUI ui{};
    auto &gpu = ui.gpu;
    assert(SUCCEEDED(factoryFn(IID_PPV_ARGS(&factory))));
    if (hardware) {
        for (UINT i=0; SUCCEEDED(factory->EnumAdapters1(i, &adapter)); ++i) {
            if (SUCCEEDED(adapter->GetDesc1(&info)) && !(info.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) &&
                SUCCEEDED(deviceFn(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&gpu.dev)))) break;
            drop(adapter);
        }
        if (!gpu.dev) {
            drop(factory);
            FreeLibrary(compiler);
            FreeLibrary(d3d);
            FreeLibrary(dxgi);
            puts("SKIP no D3D12 hardware adapter");
            return 77;
        }
    } else {
        // WARP is explicitly selected for offscreen CI only. The shipped
        // component presenter uses its bitmap path on a software-only host.
        assert(SUCCEEDED(factory->EnumWarpAdapter(IID_PPV_ARGS(&adapter))));
        assert(SUCCEEDED(adapter->GetDesc1(&info)));
        assert(SUCCEEDED(deviceFn(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&gpu.dev))));
    }
    char adapterName[512] = {};
    WideCharToMultiByte(CP_UTF8,0,info.Description,-1,adapterName,sizeof adapterName,nullptr,nullptr);
    fprintf(stderr,"D3D12 %s: %s (vendor=%04x device=%04x flags=%u)\n",
            hardware ? "hardware" : "WARP",adapterName,info.VendorId,info.DeviceId,info.Flags);
    drop(adapter);
    drop(factory);
    D3D12_COMMAND_QUEUE_DESC q = {};
    assert(SUCCEEDED(gpu.dev->CreateCommandQueue(&q, IID_PPV_ARGS(&gpu.queue))));
    assert(SUCCEEDED(gpu.dev->CreateCommandAllocator(q.Type, IID_PPV_ARGS(&gpu.allocator))));
    assert(SUCCEEDED(gpu.dev->CreateCommandList(0, q.Type, gpu.allocator, nullptr, IID_PPV_ARGS(&gpu.cmd))));
    assert(SUCCEEDED(gpu.cmd->Close()));
    assert(SUCCEEDED(gpu.dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&gpu.fence))));
    gpu.event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    assert(gpu.event && ui.createPipeline());
    assert(!componentNativeSoftware(&ui));

    ID3D12Resource *color = nullptr, *readback = nullptr;
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC d = {};
    d.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    d.Width = d.Height = 64;
    d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
    d.Format = Surface::format;
    d.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    assert(SUCCEEDED(gpu.dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
        D3D12_RESOURCE_STATE_PRESENT, nullptr, IID_PPV_ARGS(&color))));
    heap.Type = D3D12_HEAP_TYPE_READBACK;
    d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    d.Width = 256;
    d.Height = 1;
    d.Format = DXGI_FORMAT_UNKNOWN;
    d.Flags = D3D12_RESOURCE_FLAG_NONE;
    assert(SUCCEEDED(gpu.dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
        D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&readback))));

    float instances[4][56] = {};
    for (auto &r : instances) {
        r[2] = r[3] = r[6] = r[7] = r[42] = r[43] = 64;
        r[28] = r[32] = r[35] = r[54] = r[55] = 1;
    }
    instances[0][15] = 1;
    instances[1][38] = 6;
    for (int i = 2; i < 4; ++i) {
        instances[i][38] = 7;
        instances[i][28] = 0.5f;
    }
    auto pixel = [&](Frame frame, unsigned count, unsigned channel, int expected) {
        size_t len = count * sizeof(instances[0]);
        assert(frame.validate(64, 64, len));
        assert(ui.prepareLayers(frame, 64, 64) && ui.prepareImages(frame));
        assert(ui.record(color, frame, 64, 64, 1, instances, len));
        transition(gpu.cmd, color, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_COPY_SOURCE);
        D3D12_TEXTURE_COPY_LOCATION src = {}, dst = {};
        src.pResource = color;
        dst.pResource = readback;
        dst.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        dst.PlacedFootprint.Footprint = {Surface::format, 1, 1, 1, 256};
        D3D12_BOX middle = {31,31,0,32,32,1};
        gpu.cmd->CopyTextureRegion(&dst, 0, 0, 0, &src, &middle);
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
    };
    uint8_t texel[4] = {255,0,0,255};
    uintptr_t images[][6] = {{1,1,1,1,1,(uintptr_t)texel}};
    const uint32_t layers[][2] = {{1,1},{1,1},{2,0},{3,0}};
    Frame f{images,1,layers,4,0,0};
    pixel(f, 4, 0, 64);
    images[0][2]++;
    texel[0] = 0;
    texel[1] = 255;
    pixel(f, 4, 1, 64); // replacement under the same image id
#ifndef HOP_TEST_D3D_FENCE
    auto submitImage = [&] {
        ++images[0][2];
        assert(ui.prepare(f, 64, 64, sizeof instances));
        const unsigned index = ui.bindings[0];
        assert(ui.images[index].bitmap.staging);
        assert(ui.submit(color, f, 64, 64, 1, instances, sizeof instances, [] { return S_OK; }));
        return index;
    };
    const auto icon = submitImage();
    assert(ui.framePending && ui.images[icon].bitmap.staging);
#endif
    uint8_t mask = 128;
    componentNativeAtlas(&ui, 0, 4, 7, 1, 1, &mask);
#ifndef HOP_TEST_D3D_FENCE
    assert(!ui.framePending && !ui.images[icon].bitmap.staging);
    // A single large one-off image should not pin a second copy while idle.
    constexpr unsigned edge = 320;
    auto pixels = calloc(edge*edge, 4);
    assert(pixels);
    images[0][3] = images[0][4] = edge;
    images[0][5] = (uintptr_t)pixels;
    const auto photo = submitImage();
    assert(!ui.framePending && !ui.images[photo].bitmap.staging);
    free(pixels);
#endif
    instances[1][38] = 4;
    instances[1][14] = instances[1][15] = 1;
    instances[1][52] = 4.5f/1024;
    instances[1][53] = 7.5f/1024;
    instances[1][54] = instances[1][55] = 0;
    pixel({}, 2, 2, 128); // partial coverage atlas upload
    // The right edge of a red half-plane reaches 75% at x=31.
    instances[1][38] = 0;
    instances[1][12] = 1;
    instances[1][14] = 0;
    instances[1][2] = instances[1][6] = 32;
    const uint32_t blur[][2] = {{2,2},{0,4},{64,64},{0x3f000000,1},{0x3f800000,0x3e800000}};
    pixel({nullptr,0,blur,5,0,0}, 2, 0, 191);
#ifdef HOP_TEST_D3D_FENCE
    benchmarkFence(ui,info,hardware,color,readback);
#else
    Frame closing{};
    assert(ui.prepare(closing, 64, 64, 2*sizeof instances[0]));
    assert(ui.submit(color, closing, 64, 64, 1, instances, 2*sizeof instances[0], [] { return S_OK; }));
    assert(ui.framePending);
    auto fence = gpu.fence;
    fence->AddRef();
    const auto serial = gpu.serial;
    ui.disableGPU();
    assert(fence->GetCompletedValue() == serial);
    drop(fence);
#endif
    drop(readback);
    drop(color);
    assert(componentNativeSoftware(&ui));
    FreeLibrary(compiler);
    FreeLibrary(d3d);
    FreeLibrary(dxgi);
    puts(hardware ? "Windows Thunder hardware pixels passed" : "Windows Thunder WARP pixels passed");
    return 0;
}
#endif

#ifdef _WIN32
#ifndef HOP_TEST_WARP
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include "bitmap.h"
#endif

struct GdiTarget {
    HDC dc;
    HBITMAP bitmap;
    HGDIOBJ old;
    void *bits;

    GdiTarget(unsigned w, unsigned h) : dc(CreateCompatibleDC(nullptr)), bits(nullptr) {
        assert(dc);
        BITMAPINFO info = {};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = w;
        info.bmiHeader.biHeight = -LONG(h);
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
        assert(bitmap && bits);
        old = SelectObject(dc, bitmap);
        assert(old);
    }

    ~GdiTarget() {
        SelectObject(dc, old);
        DeleteObject(bitmap);
        DeleteDC(dc);
    }
};

// Non-aligned source, odd pitch, multiple full bands and a short final
// band. A clipped tile must not overwrite any unchanged pixel beside it.
static void gdiBands() {
    constexpr unsigned w = 1027, h = 273;
    constexpr size_t len = w * h * 4;
    auto *storage = static_cast<unsigned char *>(malloc(len + 1));
    assert(storage);
    auto *pixels = storage + 1;
    auto fill = [&](unsigned char salt) {
        for (size_t i = 0; i < len; ++i)
            pixels[i] = static_cast<unsigned char>(i * 37 + (i >> 8) + salt);
    };
    fill(0);
    unsigned char sample[4 * 7 + 2] = {};
    packBgra(sample + 1, pixels, 7); // vector and scalar tail include alpha
    const unsigned channels[] = {2, 1, 0, 3};
    for (unsigned i = 0; i < 7; ++i)
        for (unsigned c = 0; c < 4; ++c)
            assert(sample[1 + 4*i + c] == pixels[4*i + channels[c]]);
    assert(!sample[0] && !sample[29]);

    GdiTarget target(w, h);
    HDC dc = target.dc;
    ComponentGdiBitmap bitmap = {};
    auto check = [&](bool updated) {
        GdiFlush();
        const auto *bgr = static_cast<const unsigned char *>(target.bits);
        for (unsigned y = 0; y < h; ++y) {
            for (unsigned x = 0; x < w; ++x) {
                const unsigned offset = 4 * (y*w+x);
                const bool changed = updated && x >= 6 && y >= 5;
                for (unsigned c = 0; c < 4; ++c) {
                    const unsigned i = offset + c;
                    const unsigned byte = i * 37 + (i >> 8);
                    assert(pixels[i] == ((byte + (updated ? 91 : 0)) & 255));
                    if (c < 3) assert(bgr[offset+2-c] == ((byte + (changed ? 91 : 0)) & 255));
                }
            }
        }
    };
    assert(bitmap.submit(dc,w,h,pixels,nullptr) == len);
    assert(bitmap.capacity && bitmap.capacity <= 256 * 1024);
    check(false);
    fill(91);
    const uint32_t tile[] = {6,5,UINT32_MAX,UINT32_MAX};
    assert(bitmap.submit(dc,w,h,pixels,tile) == (w-6)*(h-5)*4);
    assert(bitmap.capacity <= 256 * 1024);
    check(true);
    assert(!bitmap.submit(dc,16385,1,pixels,nullptr));
    assert(!bitmap.submit(dc,1,16385,pixels,nullptr));
    bitmap.close();
    assert(!bitmap.capacity && !bitmap.scratch);
    free(storage);
    puts("Windows GDI band and color checks passed");
}

// Keep GDI tests independent of GPU or WARP support. Compare every pixel,
// including untouched pixels outside each update, on a real offscreen DC.
static void gdiDamage() {
    GdiTarget target(8, 7);
    HDC dc = target.dc;
    ComponentGdiBitmap bitmap = {};
    uint32_t rgba[56], expected[56] = {};
    unsigned color = 0;
    auto check = [&](unsigned w, unsigned h, const uint32_t *dirty,
                     unsigned left, unsigned top, unsigned dx, unsigned dy) {
        ++color;
        for (unsigned y = 0; y < h; ++y)
            for (unsigned x = 0; x < w; ++x)
                rgba[y*w+x] = 0xff000000 | RGB(x + 40, y + 20, color);
        assert(bitmap.submit(dc, w, h, reinterpret_cast<unsigned char *>(rgba), dirty) == dx*dy*4);
        for (unsigned y = top; y < top + dy; ++y)
            for (unsigned x = left; x < left + dx; ++x)
                expected[y*8+x] = rgba[y*w+x] & 0xffffff;
        for (unsigned y = 0; y < 7; ++y)
            for (unsigned x = 0; x < 8; ++x)
                assert(GetPixel(dc, x, y) == expected[y*8+x]);
    };
    const uint32_t tile[] = {2,1,3,3}, edge[] = {6,5,UINT32_MAX,UINT32_MAX};
    const uint32_t rows[] = {0,3,8,2}, outside[] = {8,0,2,1};
    check(8,7,tile,0,0,8,7); // initial paint
    check(8,7,tile,2,1,3,3);
    check(8,7,edge,6,5,2,2);
    check(8,7,rows,0,3,8,2);
    // Fill *all* source pixels with a different value, then request only
    // opposite corners. A bounding-box copy would corrupt the middle.
    const uint32_t corners[][4] = {{0,0,1,1}, {6,5,2,2}};
    for (auto &p : rgba) p = 0xff557733;
    auto src = reinterpret_cast<unsigned char *>(rgba);
    assert(bitmap.submitRegions(dc,8,7,src,corners,2) == 5*4);
    for (unsigned y = 0; y < 7; ++y)
        for (unsigned x = 0; x < 8; ++x)
            assert(GetPixel(dc,x,y) == ((!x && !y) || (x>=6 && y>=5) ? 0x557733 : expected[y*8+x]));
    const uint32_t invalid[][4] = {{0,0,1,1}, {8,0,2,1}};
    assert(bitmap.submitRegions(dc,8,7,src,invalid,2) == sizeof(rgba));
    assert(GetPixel(dc,4,3) == 0x557733);
    check(8,7,outside,0,0,8,7); // invalid bounds
    check(7,6,tile,0,0,7,6); // resize changes pitch
    check(7,6,tile,2,1,3,3);
    check(7,6,nullptr,0,0,7,6); // exposure
    assert(!bitmap.submit(nullptr,7,6,reinterpret_cast<unsigned char *>(rgba),tile));
    check(7,6,tile,0,0,7,6); // invalidated after failed present
    bitmap.close();
    puts("Windows GDI damage pixels passed");
}
#endif

int main(int argc, char **argv) {
#if defined(_WIN32) && defined(HOP_TEST_WARP) && defined(HOP_TEST_D3D_FENCE)
    if (argc!=2 || (strcmp(argv[1],"warp") && strcmp(argv[1],"hardware"))) {
        fprintf(stderr,"usage: fence.exe warp|hardware\n");
        return 2;
    }
    return offscreen(!strcmp(argv[1],"hardware"));
#else
    (void)argc;
    (void)argv;
#ifdef _WIN32
    gdiDamage();
    gdiBands();
#endif
#if defined(_WIN32) && defined(HOP_TEST_WARP)
    assert(offscreen(false)==0);
#endif
    composition();
    backdropPass();
    batches();
    malformed();
    deadlines();
    puts("Windows Thunder frame and wake tests passed");
#endif
}
