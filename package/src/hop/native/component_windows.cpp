// Thunder component host for NativeWrapper's child HWND. NativeWrapper owns
// the message pump, input, IME, DPI and frame pacing. No scene host or Dawn.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <dxgi1_4.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include "software.h"
#include "bitmap.h"
#include "component_windows_frame.h"

namespace {
using namespace component_windows;
#define HOP_COMPONENT_UI_ONLY
#include "d3d12_backend.h"
#undef HOP_COMPONENT_UI_ONLY

// The Spark runner owns a single scheduler for all document slots.
#ifndef HOP_SPARK_RUNNER
// A worker cannot create a timer on the event thread. Keep the actual wake
// records in process memory and post only a notification, never a pointer.
struct Dispatcher {
    SRWLOCK lock;
    HWND hwnd;
    unsigned clients;
    bool posted;
    Deadlines queue;
    static constexpr UINT dispatch = WM_APP + 41;
    static constexpr auto name = L"Electrobun.Thunder.ComponentTimer";

    static LRESULT CALLBACK proc(HWND, UINT, WPARAM, LPARAM);

    bool acquire() {
        if (clients) {
            ++clients;
            return true;
        }
        WNDCLASSW cls = {};
        cls.hInstance = GetModuleHandleW(nullptr);
        cls.lpszClassName = name;
        cls.lpfnWndProc = proc;
        if (!RegisterClassW(&cls)) return false;
        HWND window = CreateWindowExW(0, name, nullptr, 0, 0, 0, 0, 0, HWND_MESSAGE,
                                      nullptr, cls.hInstance, nullptr);
        if (!window) {
            UnregisterClassW(name, cls.hInstance);
            return false;
        }
        AcquireSRWLockExclusive(&lock);
        hwnd = window;
        ReleaseSRWLockExclusive(&lock);
        clients = 1;
        return true;
    }

    void release() {
        if (--clients) return;
        AcquireSRWLockExclusive(&lock);
        HWND window = hwnd;
        hwnd = nullptr;
        posted = false;
        queue.clear();
        ReleaseSRWLockExclusive(&lock);
        KillTimer(window, 1);
        DestroyWindow(window);
        UnregisterClassW(name, GetModuleHandleW(nullptr));
    }

    void enqueue(Wake job) {
        AcquireSRWLockExclusive(&lock);
        bool earlier = !queue.len || queue.jobs[0].due > job.due;
        if (hwnd && queue.add(job) && earlier && !posted) {
            posted = PostMessageW(hwnd, dispatch, 0, 0) != 0;
            if (!posted) queue.pop();
        }
        ReleaseSRWLockExclusive(&lock);
    }

    void run(HWND window, bool notification) {
        // Bound work per message. Never call guest code holding the lock.
        Wake ready[32];
        unsigned n = 0;
        uint64_t now = GetTickCount64();
        KillTimer(window, 1);
        AcquireSRWLockExclusive(&lock);
        if (notification) posted = false;
        while (queue.len && queue.jobs[0].due <= now && n < 32)
            ready[n++] = queue.pop();
        if (queue.len && !posted) {
            uint64_t due = queue.jobs[0].due;
            uint64_t remaining = due > now ? due-now : 0;
            if (!remaining || !SetTimer(window, 1, UINT(remaining > USER_TIMER_MAXIMUM
                                                            ? USER_TIMER_MAXIMUM : remaining), nullptr))
                posted = PostMessageW(window, dispatch, 0, 0) != 0;
        }
        ReleaseSRWLockExclusive(&lock);
        for (unsigned i = 0; i < n; ++i) ready[i].call(ready[i].ticket);
    }
};

Dispatcher dispatcher = {};
LRESULT CALLBACK Dispatcher::proc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    if (msg == dispatch || (msg == WM_TIMER && w == 1)) {
        dispatcher.run(hwnd, msg == dispatch);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, w, l);
}

#endif

static constexpr char source[] =
#include "component_windows_shader.inc"
;

static bool success(HRESULT hr, int line) {
    if (SUCCEEDED(hr)) return true;
    fprintf(stderr, "Thunder component D3D12 line %d: %08lx\n", line, (unsigned long)hr);
    return false;
}
#define CHECK(call) do { if (!success((call), __LINE__)) return false; } while (0)

bool uploadBuffer(ID3D12Device *dev, size_t size, ID3D12Resource **result) {
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_UPLOAD;
    D3D12_RESOURCE_DESC d = {};
    d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    d.Width = size;
    d.Height = d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
    d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    CHECK(dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
                                       D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(result)));
    return true;
}

void transition(ID3D12GraphicsCommandList *cmd, ID3D12Resource *res,
                D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
    D3D12_RESOURCE_BARRIER barrier = {};
    barrier.Transition = {res, 0, before, after};
    cmd->ResourceBarrier(1, &barrier);
}

constexpr auto sampled = D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE;
constexpr auto target = D3D12_RESOURCE_STATE_RENDER_TARGET;
constexpr auto copying = D3D12_RESOURCE_STATE_COPY_DEST;

struct Bitmap {
    ID3D12Resource *texture, *staging;
    DXGI_FORMAT format;
    unsigned width, height, bpp, pitch;
    D3D12_BOX dirty;

    void close() {
        drop(staging);
        drop(texture);
        *this = {};
    }

    bool create(ID3D12Device *dev, UINT w, UINT h, bool mono, bool layer,
                D3D12_CPU_DESCRIPTOR_HANDLE srv) {
        width = w;
        height = h;
        bpp = mono ? 1 : 4;
        pitch = (w*bpp + 255) & ~255u;
        format = mono ? DXGI_FORMAT_R8_UNORM : Surface::format;
        D3D12_HEAP_PROPERTIES heap = {};
        heap.Type = D3D12_HEAP_TYPE_DEFAULT;
        D3D12_RESOURCE_DESC d = {};
        d.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        d.Width = w;
        d.Height = h;
        d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
        d.Format = format;
        if (layer) d.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
        CHECK(dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d, sampled,
                                          nullptr, IID_PPV_ARGS(&texture)));
        dev->CreateShaderResourceView(texture, nullptr, srv);
        return layer || uploadBuffer(dev, size_t(pitch)*h, &staging);
    }

    // Atlas callbacks can arrive many times before one frame. Retain their
    // staging buffer and issue a single upload of the dirty bounds per map.
    bool write(unsigned x, unsigned y, unsigned w, unsigned h, const void *pixels) {
        if (!staging || !inside(x, y, w, h, width, height)) return false;
        void *mapped = nullptr;
        D3D12_RANGE reads = {};
        CHECK(staging->Map(0, &reads, &mapped));
        const size_t start = y*pitch + x*bpp;
        for (unsigned i = 0; i < h; ++i) {
            auto *dst = static_cast<char *>(mapped) + start + i*pitch;
            if (pixels) memcpy(dst, static_cast<const char *>(pixels) + i*w*bpp, w*bpp);
            else memset(dst, 0, w*bpp);
        }
        D3D12_RANGE writes = {start, start + (h-1)*pitch + w*bpp};
        staging->Unmap(0, &writes);
        if (!dirty.right) dirty = {x, y, 0, x+w, y+h, 1};
        if (dirty.left > x) dirty.left = x;
        if (dirty.top > y) dirty.top = y;
        if (dirty.right < x+w) dirty.right = x+w;
        if (dirty.bottom < y+h) dirty.bottom = y+h;
        return true;
    }

    void upload(ID3D12GraphicsCommandList *cmd) {
        if (!dirty.right) return;
        transition(cmd, texture, sampled, copying);
        D3D12_TEXTURE_COPY_LOCATION src = {}, dst = {};
        src.pResource = staging;
        src.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        src.PlacedFootprint.Footprint = {format, width, height, 1, pitch};
        dst.pResource = texture;
        cmd->CopyTextureRegion(&dst, dirty.left, dirty.top, 0, &src, &dirty);
        transition(cmd, texture, copying, sampled);
        dirty = {};
    }
};

struct Image {
    Bitmap bitmap;
    uintptr_t id, revision;
    bool used;
};

struct WindowsUI {
    HWND hwnd;
    void *view;
    bool (*takeExposure)(void *);
    bool justPresented;
    ComponentGdiBitmap bitmap;
    Surface gpu;
    bool framePending, largeImageUpload;
    ID3D12DescriptorHeap *textures;
    ID3D12PipelineState *blurPipeline;
    unsigned rtvStride, srvStride;
    Bitmap maps[3], layers[maxLayers];
    Image images[maxTextures];
    uint16_t *bindings;
    size_t bindingCapacity;

    static constexpr unsigned firstLayer = 3;
    static constexpr unsigned firstImage = firstLayer + maxLayers;

    D3D12_CPU_DESCRIPTOR_HANDLE rtv(unsigned index) {
        auto h = gpu.rtv->GetCPUDescriptorHandleForHeapStart();
        h.ptr += rtvStride * index;
        return h;
    }

    D3D12_CPU_DESCRIPTOR_HANDLE srv(unsigned index) {
        auto h = textures->GetCPUDescriptorHandleForHeapStart();
        h.ptr += srvStride * index;
        return h;
    }

    D3D12_GPU_DESCRIPTOR_HANDLE shaderView(unsigned index) {
        auto h = textures->GetGPUDescriptorHandleForHeapStart();
        h.ptr += srvStride * index;
        return h;
    }

    void disableGPU() {
        // Closing a window may be the first operation after a successful
        // submission. The queue can still reference every object below.
        finishFrame();
        for (auto &map : maps) map.close();
        for (auto &layer : layers) layer.close();
        for (auto &image : images) image.bitmap.close();
        free(bindings);
        bindings = nullptr;
        bindingCapacity = 0;
        drop(blurPipeline);
        drop(textures);
        gpu.close();
        gpu = {};
    }

    bool initGPU() {
        return sizeof(source) > 1 && gpu.init(hwnd, nullptr, false) && createPipeline();
    }

    bool createPipeline() {
        auto serialize = (decltype(&D3D12SerializeRootSignature))GetProcAddress(
            GetModuleHandleW(L"d3d12.dll"), "D3D12SerializeRootSignature");
        auto compile = (decltype(&D3DCompile))GetProcAddress(
            GetModuleHandleW(L"d3dcompiler_47.dll"), "D3DCompile");
        if (!serialize || !compile) return false;

        D3D12_DESCRIPTOR_RANGE ranges[2] = {
            {D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 3, 2, 0, 0},
            {D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 1, 5, 0, 0},
        };
        D3D12_ROOT_PARAMETER params[5] = {};
        params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
        params[0].Constants = {0, 0, 4};
        params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;
        params[1].Descriptor.ShaderRegister = 1;
        for (unsigned i = 0; i < 2; ++i) {
            params[i+2].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
            params[i+2].DescriptorTable = {1, &ranges[i]};
            params[i+2].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        }
        params[4].ParameterType = D3D12_ROOT_PARAMETER_TYPE_CBV;
        params[4].Descriptor.ShaderRegister = 1;
        params[4].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_STATIC_SAMPLER_DESC sampler = {};
        sampler.Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        sampler.MaxAnisotropy = 1;
        sampler.ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS;
        sampler.MaxLOD = D3D12_FLOAT32_MAX;
        sampler.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_ROOT_SIGNATURE_DESC layout = {};
        layout.Flags = D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT;
        layout.NumParameters = 5;
        layout.pParameters = params;
        layout.NumStaticSamplers = 1;
        layout.pStaticSamplers = &sampler;
        ID3DBlob *blob = nullptr, *vs = nullptr, *ps = nullptr;
        LocalRelease<ID3DBlob> cleanup{blob}, cleanupVS{vs}, cleanupPS{ps};
        CHECK(serialize(&layout, D3D_ROOT_SIGNATURE_VERSION_1, &blob, nullptr));
        CHECK(gpu.dev->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(),
                                           IID_PPV_ARGS(&gpu.rootSignature)));
        auto stage = [&](const char *entry, const char *profile, ID3DBlob **out, bool blur = false) {
            const D3D_SHADER_MACRO defines[] = {{"HOP_BACKDROP","1"},{nullptr,nullptr}};
            ID3DBlob *errors = nullptr;
            HRESULT result = compile(source, sizeof(source)-1, nullptr, blur ? defines : nullptr, nullptr, entry,
                                     profile, 0, 0, out, &errors);
            if (FAILED(result) && errors)
                fprintf(stderr, "Thunder component shader %s: %.*s\n", entry,
                        int(errors->GetBufferSize()), static_cast<char *>(errors->GetBufferPointer()));
            drop(errors);
            return success(result, __LINE__);
        };
        if (!stage("vs_main", "vs_5_0", &vs) || !stage("fs_main", "ps_5_0", &ps)) return false;
        D3D12_GRAPHICS_PIPELINE_STATE_DESC p = {};
        p.pRootSignature = gpu.rootSignature;
        p.VS = {vs->GetBufferPointer(), vs->GetBufferSize()};
        p.PS = {ps->GetBufferPointer(), ps->GetBufferSize()};
        p.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        p.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
        p.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
        p.RasterizerState.DepthClipEnable = TRUE;
        auto &blend = p.BlendState.RenderTarget[0];
        blend.BlendEnable = TRUE;
        blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
        blend.SrcBlend = blend.SrcBlendAlpha = D3D12_BLEND_ONE;
        blend.DestBlend = blend.DestBlendAlpha = D3D12_BLEND_INV_SRC_ALPHA;
        blend.BlendOp = blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
        p.DepthStencilState.DepthFunc = D3D12_COMPARISON_FUNC_ALWAYS;
        p.NumRenderTargets = 1;
        p.RTVFormats[0] = Surface::format;
        p.SampleDesc.Count = 1;
        p.SampleMask = UINT_MAX;
        CHECK(gpu.dev->CreateGraphicsPipelineState(&p, IID_PPV_ARGS(&gpu.pipeline)));

        ID3DBlob *blurVS = nullptr, *blurPS = nullptr;
        LocalRelease<ID3DBlob> cleanupBlurVS{blurVS}, cleanupBlurPS{blurPS};
        if (stage("vs_fullscreen", "vs_5_0", &blurVS, true) &&
            stage("fs_backdrop", "ps_5_0", &blurPS, true)) {
            p.VS = {blurVS->GetBufferPointer(), blurVS->GetBufferSize()};
            p.PS = {blurPS->GetBufferPointer(), blurPS->GetBufferSize()};
            blend.BlendEnable = FALSE;
            if (FAILED(gpu.dev->CreateGraphicsPipelineState(&p, IID_PPV_ARGS(&blurPipeline))))
                blurPipeline = nullptr;
        }

        D3D12_DESCRIPTOR_HEAP_DESC heap = {};
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        heap.NumDescriptors = 1 + maxLayers;
        CHECK(gpu.dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&gpu.rtv)));
        rtvStride = gpu.dev->GetDescriptorHandleIncrementSize(heap.Type);
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        heap.NumDescriptors = firstImage + maxTextures;
        heap.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
        CHECK(gpu.dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&textures)));
        srvStride = gpu.dev->GetDescriptorHandleIncrementSize(heap.Type);
        for (unsigned i = 0; i < 3; ++i) {
            unsigned w = i == 2 ? 256 : 1024, h = i == 2 ? 512 : 1024;
            if (!maps[i].create(gpu.dev, w, h, i == 0, false, srv(i)) ||
                !maps[i].write(0, 0, w, h, nullptr)) return false;
        }
        return true;
    }

    bool prepareLayers(const Frame &frame, unsigned w, unsigned h) {
        for (unsigned i = 0; i < maxLayers; ++i) {
            auto &layer = layers[i];
            if (i >= frame.peak || layer.width != w || layer.height != h) layer.close();
            if (i < frame.peak && !layer.texture) {
                if (!layer.create(gpu.dev, w, h, false, true, srv(firstLayer+i))) return false;
                gpu.dev->CreateRenderTargetView(layer.texture, nullptr, rtv(i+1));
            }
        }
        return true;
    }

    // Retain only the images this frame depends on. Reject oversized frames
    // to the CPU path before recording any commands on the shared list.
    bool prepareImages(const Frame &frame) {
        if (frame.imageCount > bindingCapacity) {
            auto *p = static_cast<uint16_t *>(realloc(bindings, frame.imageCount*sizeof(*bindings)));
            if (!p) return false;
            bindings = p;
            bindingCapacity = frame.imageCount;
        }
        for (auto &image : images) image.used = false;
        auto lookup = [&](const uintptr_t *r) -> unsigned {
            for (unsigned j = 0; j < maxTextures; ++j) {
                const auto &img = images[j];
                if (img.bitmap.texture && img.id == r[1] && img.revision == r[2] &&
                    img.bitmap.width == r[3] && img.bitmap.height == r[4]) return j;
            }
            return maxTextures;
        };
        size_t remaining = maxTextureBytes;
        for (size_t i = 0; i < frame.imageCount; ++i) {
            unsigned j = lookup(frame.images[i]);
            bindings[i] = uint16_t(j);
            if (j < maxTextures && !images[j].used) {
                images[j].used = true;
                remaining -= size_t(images[j].bitmap.pitch)*images[j].bitmap.height;
            }
        }
        for (auto &image : images) if (!image.used) image.bitmap.close();
        unsigned available = 0;
        for (size_t i = 0; i < frame.imageCount; ++i) {
            if (bindings[i] < maxTextures) continue;
            const auto &r = frame.images[i];
            unsigned j = lookup(r);
            if (j == maxTextures) {
                while (available < maxTextures && images[available].used) ++available;
                if (available == maxTextures) return false;
                unsigned w = unsigned(r[3]), h = unsigned(r[4]);
                size_t bytes = size_t((w*4+255) & ~255u)*h;
                if (bytes > remaining) return false;
                remaining -= bytes;
                j = available++;
                auto &img = images[j];
                if (!img.bitmap.create(gpu.dev, w, h, false, false, srv(firstImage+j)) ||
                    !img.bitmap.write(0, 0, w, h, reinterpret_cast<const void *>(r[5]))) {
                    img.bitmap.close();
                    return false;
                }
                img.id = r[1];
                img.revision = r[2];
                img.used = true;
            }
            bindings[i] = uint16_t(j);
        }
        return true;
    }

    bool record(ID3D12Resource *back, const Frame &frame, unsigned w, unsigned h, float scale,
                const void *bytes, size_t len) {
        // The swapchain and the CPU raster fallback share this upload buffer.
        // prepare() and the raster path both retire the preceding use.
        const bool hasBlur = frame.backdrop.pairs > 0;
        constexpr size_t alignment = D3D12_CONSTANT_BUFFER_DATA_PLACEMENT_ALIGNMENT;
        static_assert(sizeof(frame.backdrop.parameters) <= alignment);
        const size_t uniforms = (len + alignment - 1) & ~(alignment - 1);
        const size_t total = hasBlur ? uniforms + 2*alignment : len;
        if (hasBlur && (!blurPipeline || total < len)) return false;
        if (total > gpu.capacity) {
            drop(gpu.upload);
            gpu.capacity = 0;
            if (!uploadBuffer(gpu.dev, total, &gpu.upload)) return false;
            gpu.capacity = total;
        }
        if (len) {
            D3D12_RANGE reads = {};
            void *dst = nullptr;
            CHECK(gpu.upload->Map(0, &reads, &dst));
            memcpy(dst, bytes, len);
            if (hasBlur) {
                UIBackdrop blur = frame.backdrop;
                for (unsigned axis = 0; axis < 2; ++axis) {
                    blur.axis(w,h,axis);
                    memcpy(static_cast<uint8_t *>(dst) + uniforms + axis*alignment,
                           blur.parameters, sizeof(blur.parameters));
                }
            }
            D3D12_RANGE writes = {0, total};
            gpu.upload->Unmap(0, &writes);
        }
        gpu.dev->CreateRenderTargetView(back, nullptr, rtv(0));
        auto *cmd = gpu.cmd;
        CHECK(gpu.allocator->Reset());
        CHECK(cmd->Reset(gpu.allocator, gpu.pipeline));
        for (auto &map : maps) map.upload(cmd);
        // A static view may never submit another frame. Bound the image
        // staging retained in that case, accounting for committed buffers'
        // placement alignment even when each source is just a small icon.
        constexpr size_t chunk = D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT;
        size_t staged = 0;
        for (auto &image : images) {
            auto &b = image.bitmap;
            if (!b.staging) continue;
            staged += (size_t(b.pitch)*b.height + chunk-1) & ~(chunk-1);
            b.upload(cmd);
        }
        largeImageUpload = staged > 256*1024;
        transition(cmd, back, D3D12_RESOURCE_STATE_PRESENT, target);

        D3D12_VIEWPORT viewport = {0, 0, float(w), float(h), 0, 1};
        D3D12_RECT scissor = {0, 0, LONG(w), LONG(h)};
        cmd->RSSetViewports(1, &viewport);
        cmd->RSSetScissorRects(1, &scissor);
        cmd->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        cmd->SetDescriptorHeaps(1, &textures);
        cmd->SetGraphicsRootSignature(gpu.rootSignature);
        const float params[4] = {float(w), float(h), scale, 0};
        cmd->SetGraphicsRoot32BitConstants(0, 4, params, 0);
        cmd->SetGraphicsRootDescriptorTable(2, shaderView(0));

        auto bind = [&](unsigned depth, bool clear) {
            auto color = rtv(depth);
            cmd->OMSetRenderTargets(1, &color, FALSE, nullptr);
            if (clear) {
                const float transparent[4] = {};
                cmd->ClearRenderTargetView(color, transparent, 0, nullptr);
            }
        };
        bind(0, true);
        frame.encode([&](unsigned first, unsigned count, Texture kind, size_t index) {
            unsigned slot = 1; // A valid dummy SRV for untextured primitives.
            if (kind == Texture::image) slot = firstImage + bindings[index];
            if (kind == Texture::layer) slot = firstLayer + unsigned(index);
            // SV_InstanceID starts at zero. Offset the raw SRV so both
            // shader stages read the same slice of the primitive stream.
            cmd->SetGraphicsRootShaderResourceView(1, gpu.upload->GetGPUVirtualAddress()
                                                      + uint64_t(first)*primitiveBytes);
            cmd->SetGraphicsRootDescriptorTable(3, shaderView(slot));
            cmd->DrawInstanced(4, count, 0, 0);
        }, [&](unsigned depth, bool push) {
            if (push) {
                transition(cmd, layers[depth-1].texture, sampled, target);
                bind(depth, true);
            } else {
                bind(depth, false);
                transition(cmd, layers[depth].texture, target, sampled);
            }
        }, [&] {
            auto *sourceCopy = layers[0].texture;
            auto *intermediate = layers[1].texture;
            cmd->OMSetRenderTargets(0, nullptr, FALSE, nullptr);
            transition(cmd, back, target, D3D12_RESOURCE_STATE_COPY_SOURCE);
            transition(cmd, sourceCopy, sampled, copying);
            cmd->CopyResource(sourceCopy, back);
            transition(cmd, sourceCopy, copying, sampled);
            transition(cmd, back, D3D12_RESOURCE_STATE_COPY_SOURCE, target);

            const auto &b = frame.backdrop;
            D3D12_RECT box = {LONG(b.x), LONG(b.y), LONG(b.right), LONG(b.bottom)};
            cmd->RSSetScissorRects(1, &box);
            cmd->SetPipelineState(blurPipeline);
            transition(cmd, intermediate, sampled, target);
            bind(2, false);
            for (unsigned axis = 0; axis < 2; ++axis) {
                if (axis) {
                    bind(0, false);
                    transition(cmd, intermediate, target, sampled);
                }
                cmd->SetGraphicsRootConstantBufferView(4, gpu.upload->GetGPUVirtualAddress()
                                                          + uniforms + axis * alignment);
                cmd->SetGraphicsRootDescriptorTable(3, shaderView(firstLayer + axis));
                cmd->DrawInstanced(3, 1, 0, 0);
            }
            cmd->SetPipelineState(gpu.pipeline);
            cmd->RSSetScissorRects(1, &scissor);
        });
        transition(cmd, back, target, D3D12_RESOURCE_STATE_PRESENT);
        return true;
    }

    bool prepare(Frame &frame, unsigned w, unsigned h, size_t len) {
        if (!frame.validate(w, h, len) || (frame.backdrop.pairs && !blurPipeline)) return false;
        // Layer replacement, image eviction and descriptor writes precede
        // allocator reset and any swapchain resize. Wait before all of them.
        if (!finishFrame()) {
            disableGPU();
            return false;
        }
        return prepareLayers(frame, w, h) && prepareImages(frame);
    }

    // One in-flight submission per window. A caller must retire the device
    // on failure, including the removed-device fence value UINT64_MAX.
    bool finishFrame() {
        if (!framePending) return true;
        framePending = false;
        UINT64 completed = gpu.fence->GetCompletedValue();
        if (completed < gpu.serial) {
            if (!gpu.wait()) return false;
            completed = gpu.fence->GetCompletedValue();
        }
        if (completed != gpu.serial) return false;
        for (auto &image : images) drop(image.bitmap.staging);
        return true;
    }

    // Offscreen tests use the same recording, submission and fence lifecycle
    // without a window or a vsync wait.
    template<class Display>
    bool submit(ID3D12Resource *back, const Frame &frame, unsigned w, unsigned h, float scale,
                const void *bytes, size_t len, Display display) {
        if (!record(back, frame, w, h, scale, bytes, len)) return false;
        CHECK(gpu.cmd->Close());
        ID3D12CommandList *lists[] = {gpu.cmd};
        gpu.queue->ExecuteCommandLists(1, lists);
        HRESULT result = display();
        if (!gpu.signal()) return false;
        // Keep the upload buffers, descriptors and image staging intact
        // until the next use. Even a failed Present follows an executed list.
        framePending = true;
        if (largeImageUpload && !finishFrame()) return false;
        CHECK(result);
        return true;
    }

    bool present(const Frame &frame, unsigned w, unsigned h, float scale,
                 const void *bytes, size_t len) {
        if ((gpu.width != w || gpu.height != h) && !gpu.resize(w, h)) return false;
        ID3D12Resource *back = nullptr;
        LocalRelease<ID3D12Resource> cleanup{back};
        CHECK(gpu.swap->GetBuffer(gpu.swap->GetCurrentBackBufferIndex(), IID_PPV_ARGS(&back)));
        return submit(back, frame, w, h, scale, bytes, len, [&] { return gpu.swap->Present(1, 0); });
    }
};
#undef CHECK

WindowsUI presenters[33] = {};
} // namespace

extern "C" WindowsUI *componentNativeCreate(unsigned slot, void *view) {
    if (!view || slot >= sizeof(presenters)/sizeof(*presenters)) return nullptr;
    auto *ui = &presenters[slot];
    if (ui->hwnd) return nullptr;
    HMODULE wrapper = GetModuleHandleW(L"libNativeWrapper.dll");
    if (!wrapper) return nullptr;
    auto handle = (void *(*)(void *))GetProcAddress(wrapper, "wgpuViewGetNativeHandle");
    HWND hwnd = handle ? static_cast<HWND>(handle(view)) : nullptr;
    if (!hwnd || GetWindowThreadProcessId(hwnd, nullptr) != GetCurrentThreadId()) return nullptr;
    for (const auto &other : presenters) if (other.hwnd == hwnd) return nullptr;
#ifndef HOP_SPARK_RUNNER
    if (!dispatcher.acquire()) return nullptr;
#endif
    ui->hwnd = hwnd;
    ui->view = view;
    ui->takeExposure = (bool (*)(void *))GetProcAddress(wrapper, "wgpuViewTakeUIExposure");
    if (forceSoftware() || !ui->initGPU()) ui->disableGPU();
    return ui;
}

extern "C" void componentNativeDestroy(WindowsUI *ui) {
    if (!ui || !ui->hwnd) return;
    ui->disableGPU();
    ui->bitmap.close();
    *ui = {};
#ifndef HOP_SPARK_RUNNER
    dispatcher.release();
#endif
}

extern "C" bool componentNativeSoftware(WindowsUI *ui) {
    return !ui || !ui->gpu.pipeline;
}

extern "C" void componentNativeAtlas(WindowsUI *ui, unsigned i, unsigned x, unsigned y,
                                      unsigned w, unsigned h, const void *pixels) {
    if (componentNativeSoftware(ui) || i >= 3 || !pixels || !w || !h) return;
    // Glyph and gradient uploads may arrive before prepare() for this frame.
    if (!ui->finishFrame() || !ui->maps[i].write(x, y, w, h, pixels)) ui->disableGPU();
}

// Dirty bounds are in framebuffer pixels. A new/reshaped surface or an
// exposed HWND has no usable prior contents. Older wrappers cannot distinguish
// real exposures from internally paced frames, so retain full blits there.
extern "C" size_t componentNativeRasterRegions(WindowsUI *ui, unsigned w, unsigned h,
                                               const void *bytes, size_t len,
                                               const uint32_t (*regions)[4], size_t count) {
    if (!ui || !ui->hwnd || ui->gpu.swap || !validDimensions(w, h) || !bytes ||
        len != size_t(w) * h * 4) return 0;
    // One exposure decision and one device context for the entire frame.
    if (regions && (!ui->takeExposure || ui->takeExposure(ui->view))) regions = nullptr;
    HDC dc = GetDC(ui->hwnd);
    const size_t written = ui->bitmap.submitRegions(dc, w, h, static_cast<const unsigned char *>(bytes), regions, count);
    if (dc) ReleaseDC(ui->hwnd, dc);
    ui->justPresented = written != 0;
    return written;
}

extern "C" size_t componentNativeRaster(WindowsUI *ui, unsigned w, unsigned h,
                                       const void *bytes, size_t len, const uint32_t *dirty) {
    if (!dirty) return componentNativeRasterRegions(ui, w, h, bytes, len, nullptr, 0);
    const uint32_t rect[][4] = {{dirty[0], dirty[1], dirty[2], dirty[3]}};
    return componentNativeRasterRegions(ui, w, h, bytes, len, rect, 1);
}

extern "C" bool componentNativeRender(WindowsUI *ui, unsigned w, unsigned h, float scale,
                                      const void *bytes, size_t len, bool raster,
                                      const uintptr_t (*images)[6], size_t imageCount,
                                      const uint32_t (*layers)[2], size_t layerCount) {
    if (!ui || !ui->hwnd || !validDimensions(w, h) || (len && !bytes)) return false;
    if (raster) {
        if (len != size_t(w)*h*4) return false;
        // An unsupported effect can fall back for one frame without losing
        // the GPU atlases. Device failure switches permanently to GDI.
        if (ui->gpu.swap) {
            if (ui->finishFrame() && ui->gpu.draw(w, h, bytes, 0)) return true;
            ui->disableGPU();
        }
        return componentNativeRaster(ui, w, h, bytes, len, nullptr) != 0;
    }
    if (componentNativeSoftware(ui) || !(scale > 0) || !isfinite(scale)) return false;
    Frame frame{images, imageCount, layers, layerCount, 0, 0};
    if (!ui->prepare(frame, w, h, len)) return false;
    if (ui->present(frame, w, h, scale, bytes, len)) return true;
    ui->disableGPU();
    return false;
}

// NativeWrapper routes WM_PAINT through the host's frame callback even if
// the damage cache skipped drawing. Reuse the Zig-owned image synchronously
// and never store its borrowed pointer beyond the callback.
extern "C" void componentNativeRepaint(WindowsUI *ui, unsigned w, unsigned h,
                                      const void *bytes, size_t len) {
    if (!ui || !ui->hwnd || ui->gpu.swap || !bytes || !validDimensions(w, h) ||
        len != size_t(w)*h*4) return;
    // Consume a second exposure even if a nested WM_PAINT arrived during a blit.
    bool exposed = ui->takeExposure ? ui->takeExposure(ui->view) : !ui->justPresented;
    if (exposed) componentNativeRaster(ui, w, h, bytes, len, nullptr);
    ui->justPresented = false;
}

#ifndef HOP_SPARK_RUNNER
extern "C" void componentWakeAfter(uint32_t ms, uint64_t ticket, void (*wake)(uint64_t)) {
    if (wake) dispatcher.enqueue({GetTickCount64()+ms, ticket, wake});
}
#endif
