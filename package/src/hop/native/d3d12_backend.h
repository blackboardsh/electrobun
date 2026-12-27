// One flip-model swapchain per child HWND. No shared state between windows.
#include <dxgi1_4.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#define HR(call)                                                                                        \
    do {                                                                                                \
        HRESULT result = (call);                                                                        \
        if (FAILED(result)) {                                                                           \
            fprintf(stderr, "Thunder D3D12 line %d: %08lx\n", __LINE__, (unsigned long)result);         \
            return false;                                                                               \
        }                                                                                               \
    } while (0)
template <class T> static void drop(T *&p) {
    if (p)
        p->Release();
    p = nullptr;
}
// Release local COM references on early device/driver failures as well.
template<class T> struct LocalRelease {
    T *&ptr;
    ~LocalRelease() { drop(ptr); }
};

#ifdef HOP_COMPONENT_UI_ONLY
static bool softwareUIAdapter(const DXGI_ADAPTER_DESC1 &info) {
    // The primary Microsoft Basic Render Driver can own the display and
    // omit DXGI_ADAPTER_FLAG_SOFTWARE. It still rasterizes on the CPU.
    // https://learn.microsoft.com/windows/win32/direct3ddxgi/d3d10-graphics-programming-guide-dxgi
    return (info.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) ||
           (info.VendorId == 0x1414 && info.DeviceId == 0x008c);
}
#endif

struct Surface {
    ID3D12Device *dev;
    ID3D12CommandQueue *queue;
    ID3D12CommandAllocator *allocator;
    ID3D12GraphicsCommandList *cmd;
    IDXGISwapChain3 *swap;
    ID3D12Fence *fence;
    HANDLE event;
    UINT64 serial;
    ID3D12RootSignature *rootSignature;
    ID3D12PipelineState *pipeline, *indexedPipeline, *transparentPipeline;
#ifndef HOP_COMPONENT_UI_ONLY
    ID3D12Resource *resources[maxResources + 1];
#endif
    ID3D12DescriptorHeap *rtv, *dsv;
    ID3D12Resource *depth, *upload;
    size_t capacity;
    UINT width, height;
    bool geometry;
    static constexpr DXGI_FORMAT format = DXGI_FORMAT_R8G8B8A8_UNORM;

    bool init(void *window, void *, bool mesh) {
        // Software presentation must also work on systems missing DirectX DLLs.
        static auto dxgi = LoadLibraryExW(L"dxgi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        static auto d3d = LoadLibraryExW(L"d3d12.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        static auto compiler =
            LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!dxgi || !d3d || !compiler)
            return false;
        static auto createFactory =
            (decltype(&CreateDXGIFactory1))GetProcAddress(dxgi, "CreateDXGIFactory1");
        static auto createDevice =
            (decltype(&D3D12CreateDevice))GetProcAddress(d3d, "D3D12CreateDevice");
        static auto serialize =
            (decltype(&D3D12SerializeRootSignature))GetProcAddress(d3d, "D3D12SerializeRootSignature");
        static auto compile = (decltype(&D3DCompile))GetProcAddress(compiler, "D3DCompile");
        if (!createFactory || !createDevice || !serialize || !compile)
            return false;
        geometry = mesh;
        IDXGIFactory4 *factory = nullptr;
        LocalRelease<IDXGIFactory4> release_factory{factory};
        HR(createFactory(IID_PPV_ARGS(&factory)));
#ifdef HOP_COMPONENT_UI_ONLY
        // WARP is a software adapter and can fault asynchronously inside
        // d3d10warp.dll. Use the UI bitmap presenter when no hardware works.
        for (UINT i = 0; ; ++i) {
            IDXGIAdapter1 *adapter = nullptr;
            LocalRelease<IDXGIAdapter1> release_adapter{adapter};
            if (FAILED(factory->EnumAdapters1(i, &adapter))) return false;
            DXGI_ADAPTER_DESC1 info = {};
            if (FAILED(adapter->GetDesc1(&info)) || softwareUIAdapter(info))
                continue;
            if (SUCCEEDED(createDevice(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev)))) break;
        }
#else
        if (FAILED(createDevice(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev)))) {
            IDXGIAdapter *warp = nullptr;
            LocalRelease<IDXGIAdapter> release_warp{warp};
            HR(factory->EnumWarpAdapter(IID_PPV_ARGS(&warp)));
            HR(createDevice(warp, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev)));
            drop(warp);
            fprintf(stderr, "Thunder using WARP\n");
        }
#endif
        D3D12_COMMAND_QUEUE_DESC q = {};
        HR(dev->CreateCommandQueue(&q, IID_PPV_ARGS(&queue)));
        HR(dev->CreateCommandAllocator(q.Type, IID_PPV_ARGS(&allocator)));
        HR(dev->CreateCommandList(0, q.Type, allocator, nullptr, IID_PPV_ARGS(&cmd)));
        HR(cmd->Close());
        HR(dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
        event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!event)
            return false;
        DXGI_SWAP_CHAIN_DESC1 desc = {};
        desc.Width = desc.Height = 1;
        desc.Format = format;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 2;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        IDXGISwapChain1 *chain = nullptr;
        LocalRelease<IDXGISwapChain1> release_chain{chain};
        HR(factory->CreateSwapChainForHwnd(queue, (HWND)window, &desc, nullptr, nullptr, &chain));
        factory->MakeWindowAssociation((HWND)window, DXGI_MWA_NO_ALT_ENTER);
        HR(chain->QueryInterface(IID_PPV_ARGS(&swap)));
        drop(chain);
        drop(factory);
        if (!mesh)
            return true;
#ifdef HOP_COMPONENT_UI_ONLY
        // Component presenters only share the swapchain and RGBA upload
        // path. The standalone Spark scene host is not linked into them.
        return false;
#else
        D3D12_DESCRIPTOR_HEAP_DESC heap = {};
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        heap.NumDescriptors = 1;
        HR(dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&rtv)));
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_DSV;
        HR(dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&dsv)));
        D3D12_ROOT_SIGNATURE_DESC signature = {};
        D3D12_ROOT_PARAMETER params[2] = {};
        params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;
        params[0].Descriptor.ShaderRegister = 1;
        params[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_VERTEX;
        params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;
        params[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        signature.NumParameters = 2;
        signature.pParameters = params;
        signature.Flags = D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT;
        ID3DBlob *blob = nullptr, *vs = nullptr, *ps = nullptr;
        HR(serialize(&signature, D3D_ROOT_SIGNATURE_VERSION_1, &blob, nullptr));
        HR(dev->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(),
                                    IID_PPV_ARGS(&rootSignature)));
        drop(blob);
        const char shader[] = R"(
            struct V {float4 p:SV_POSITION; float3 c:COLOR;};
            V vertex(float4 p:POSITION,float3 c:COLOR) { V v; v.p=p; v.c=c; return v; }
            float4 pixel(V v):SV_TARGET { return float4(v.c,1); }
        )";
        HR(compile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr, "vertex", "vs_5_0", 0, 0, &vs,
                   nullptr));
        HR(compile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr, "pixel", "ps_5_0", 0, 0, &ps,
                   nullptr));
        const D3D12_INPUT_ELEMENT_DESC layout[] = {{"POSITION", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 0,
                                                    D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
                                                   {"COLOR", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 16,
                                                    D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0}};
        D3D12_GRAPHICS_PIPELINE_STATE_DESC p = {};
        p.pRootSignature = rootSignature;
        p.InputLayout = {layout, 2};
        p.VS = {vs->GetBufferPointer(), vs->GetBufferSize()};
        p.PS = {ps->GetBufferPointer(), ps->GetBufferSize()};
        p.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        p.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
        p.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
        p.RasterizerState.DepthClipEnable = TRUE;
        auto &blend = p.BlendState.RenderTarget[0];
        blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
        blend.SrcBlend = blend.SrcBlendAlpha = D3D12_BLEND_ONE;
        blend.DestBlend = blend.DestBlendAlpha = D3D12_BLEND_ZERO;
        blend.BlendOp = blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
        p.DepthStencilState.DepthEnable = TRUE;
        p.DepthStencilState.DepthFunc = D3D12_COMPARISON_FUNC_LESS;
        p.DepthStencilState.DepthWriteMask = D3D12_DEPTH_WRITE_MASK_ALL;
        p.NumRenderTargets = 1;
        p.RTVFormats[0] = format;
        p.DSVFormat = DXGI_FORMAT_D32_FLOAT;
        p.SampleDesc.Count = 1;
        p.SampleMask = UINT_MAX;
        HR(dev->CreateGraphicsPipelineState(&p, IID_PPV_ARGS(&pipeline)));
        drop(vs);
        drop(ps);
        const char indexedShader[] = R"(
            struct Draw {
                column_major float4x4 mvp;
                float4 n0, n1, n2, dir, ambient, light, tint, flags;
            };
            StructuredBuffer<Draw> draws : register(t1);
            ByteAddressBuffer pixels : register(t0);
            struct Out {
                float4 p:SV_POSITION;
                float3 rgb:COLOR;
                float2 uv:TEXCOORD0;
                nointerpolation float4 params:TEXCOORD1;
            };
            Out vertex(float3 p:POSITION, float3 rgb:COLOR, float3 normal:NORMAL, float2 uv:TEXCOORD0, uint iid:SV_InstanceID) {
                Draw d = draws[iid];
                float3 n = d.n0.xyz*normal.x + d.n1.xyz*normal.y + d.n2.xyz*normal.z;
                n *= rsqrt(max(1e-12,dot(n,n)));
                float diffuse = max(0.,dot(n,d.dir.xyz));
                Out v;
                v.p = mul(d.mvp,float4(p,1));
                v.rgb = d.n0.w != 0 ? n*.5+.5 : rgb*d.tint.xyz*(d.ambient.xyz + diffuse*d.light.xyz);
                v.uv = uv;
                v.params = float4(d.light.w, d.tint.w, d.flags.w, d.ambient.w != 0 ? d.dir.w : -1.);
                return v;
            }
            float4 pixel(Out v, bool front:SV_IsFrontFace):SV_TARGET {
                if (!front && v.params.z == 0.) discard;
                uint2 size = (uint2)v.params.xy;
                uint2 xy = min((uint2)(saturate(v.uv)*v.params.xy), size-1);
                uint rgba = pixels.Load((xy.y*size.x+xy.x)*4);
                float alpha = v.params.w < 0 ? 1 : v.params.w*(rgba>>24)/255.;
                return float4(v.rgb*float3(rgba&255,(rgba>>8)&255,(rgba>>16)&255)*alpha/255.,alpha);
            }
        )";
        HR(compile(indexedShader, sizeof(indexedShader) - 1, nullptr, nullptr, nullptr, "vertex",
                   "vs_5_0", 0, 0, &vs, nullptr));
        HR(compile(indexedShader, sizeof(indexedShader) - 1, nullptr, nullptr, nullptr, "pixel",
                   "ps_5_0", 0, 0, &ps, nullptr));
        const D3D12_INPUT_ELEMENT_DESC attrs[] = {
            {"POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0,
             D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
            {"COLOR", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 12, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
             0},
            {"NORMAL", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 24, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
             0},
            {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 36, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
             0},
        };
        p.InputLayout = {attrs, 4};
        p.RasterizerState.FrontCounterClockwise = TRUE;
        p.VS = {vs->GetBufferPointer(), vs->GetBufferSize()};
        p.PS = {ps->GetBufferPointer(), ps->GetBufferSize()};
        HR(dev->CreateGraphicsPipelineState(&p, IID_PPV_ARGS(&indexedPipeline)));
        p.DepthStencilState.DepthWriteMask = D3D12_DEPTH_WRITE_MASK_ZERO;
        blend.BlendEnable = TRUE;
        blend.DestBlend = blend.DestBlendAlpha = D3D12_BLEND_INV_SRC_ALPHA;
        HR(dev->CreateGraphicsPipelineState(&p, IID_PPV_ARGS(&transparentPipeline)));
        drop(vs);
        drop(ps);
        return true;
#endif
    }

#ifndef HOP_COMPONENT_UI_ONLY
    void releaseResource(unsigned slot) { drop(resources[slot]); }

    bool prepare(unsigned slot) {
        if (resources[slot])
            return true;
        const Resource &r = RetainedScene::slots[slot];
        D3D12_HEAP_PROPERTIES heap = {};
        heap.Type = D3D12_HEAP_TYPE_UPLOAD;
        D3D12_RESOURCE_DESC d = {};
        d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        d.Width = slot ? r.size() : 4;
        d.Height = d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
        d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        HR(dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
                                        D3D12_RESOURCE_STATE_GENERIC_READ, nullptr,
                                        IID_PPV_ARGS(&resources[slot])));
        D3D12_RANGE reads = {};
        void *dst = nullptr;
        HR(resources[slot]->Map(0, &reads, &dst));
        if (slot)
            memcpy(dst, r.data, r.size());
        else
            memset(dst, 255, 4);
        resources[slot]->Unmap(0, nullptr);
        return true;
    }

    void drawIndexed() {
        cmd->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        for (unsigned i = 0; i < retainedScene().count;) {
            const DrawRecord &record = retainedScene().draws[i];
            const Resource &geo = RetainedScene::slots[record.geometry()];
            auto base = resources[record.geometry()]->GetGPUVirtualAddress();
            D3D12_VERTEX_BUFFER_VIEW verts = {base, geo.bytes, 44};
            D3D12_INDEX_BUFFER_VIEW indices = {base + geo.bytes, geo.indexCount * 4,
                                               DXGI_FORMAT_R32_UINT};
            cmd->SetPipelineState(record.transparent() ? transparentPipeline : indexedPipeline);
            cmd->SetGraphicsRootShaderResourceView(0,
                                                   upload->GetGPUVirtualAddress() + i * sizeof(record));
            cmd->SetGraphicsRootShaderResourceView(1,
                                                   resources[record.texture()]->GetGPUVirtualAddress());
            cmd->IASetVertexBuffers(0, 1, &verts);
            cmd->IASetIndexBuffer(&indices);
            unsigned instances = retainedScene().instances(i);
            cmd->DrawIndexedInstanced(geo.indexCount, instances, 0, 0, 0);
            i += instances;
        }
    }

#endif
    bool sync() {
        HR(queue->Signal(fence, ++serial));
        HR(fence->SetEventOnCompletion(serial, event));
        return WaitForSingleObject(event, 5000) == WAIT_OBJECT_0;
    }
    bool resize(UINT w, UINT h) {
        drop(depth);
        HR(swap->ResizeBuffers(2, w, h, format, 0));
        if (geometry) {
            D3D12_HEAP_PROPERTIES heap = {};
            heap.Type = D3D12_HEAP_TYPE_DEFAULT;
            D3D12_RESOURCE_DESC d = {};
            d.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
            d.Width = w;
            d.Height = h;
            d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
            d.Format = DXGI_FORMAT_D32_FLOAT;
            d.Flags = D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL;
            D3D12_CLEAR_VALUE clear = {};
            clear.Format = d.Format;
            clear.DepthStencil.Depth = 1;
            HR(dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
                                            D3D12_RESOURCE_STATE_DEPTH_WRITE, &clear,
                                            IID_PPV_ARGS(&depth)));
            dev->CreateDepthStencilView(depth, nullptr, dsv->GetCPUDescriptorHandleForHeapStart());
        }
        width = w;
        height = h;
        return true;
    }
    bool draw(UINT w, UINT h, const void *data, unsigned n) {
        if (!w || !h || w > 16384 || h > 16384)
            return false;
        if ((width != w || height != h) && !resize(w, h))
            return false;
        UINT pitch = (w * 4 + 255) & ~255u;
#ifdef HOP_COMPONENT_UI_ONLY
        (void)n;
        constexpr bool indexed = false;
        size_t size = size_t(h) * pitch;
#else
        const bool indexed = geometry && retainedScene().active;
        if (indexed) {
            for (unsigned i = 0; i < retainedScene().count; ++i) {
                const DrawRecord &d = retainedScene().draws[i];
                if (!prepare(d.geometry()) || !prepare(d.texture()))
                    return false;
            }
            data = retainedScene().draws;
        }
        size_t size = indexed    ? retainedScene().count * sizeof(DrawRecord)
                      : geometry ? n * 28
                                 : size_t(h) * pitch;
#endif
        if (size > capacity) {
            drop(upload);
            D3D12_HEAP_PROPERTIES heap = {};
            heap.Type = D3D12_HEAP_TYPE_UPLOAD;
            D3D12_RESOURCE_DESC d = {};
            d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
            d.Width = size;
            d.Height = d.DepthOrArraySize = d.MipLevels = d.SampleDesc.Count = 1;
            d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
            HR(dev->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &d,
                                            D3D12_RESOURCE_STATE_GENERIC_READ, nullptr,
                                            IID_PPV_ARGS(&upload)));
            capacity = size;
        }
        if (size) {
            void *mapped = nullptr;
            D3D12_RANGE reads = {};
            HR(upload->Map(0, &reads, &mapped));
            if (geometry)
                memcpy(mapped, data, size);
            else
                for (UINT y = 0; y < h; y++)
                    memcpy((char *)mapped + y * pitch, (const char *)data + y * w * 4, w * 4);
            upload->Unmap(0, nullptr);
        }
        HR(allocator->Reset());
        HR(cmd->Reset(allocator, indexed ? indexedPipeline : pipeline));
        ID3D12Resource *back = nullptr;
        LocalRelease<ID3D12Resource> release_back{back};
        HR(swap->GetBuffer(swap->GetCurrentBackBufferIndex(), IID_PPV_ARGS(&back)));
        D3D12_RESOURCE_BARRIER barrier = {};
        auto &t = barrier.Transition;
        t.pResource = back;
        t.StateBefore = D3D12_RESOURCE_STATE_PRESENT;
        t.StateAfter = geometry ? D3D12_RESOURCE_STATE_RENDER_TARGET : D3D12_RESOURCE_STATE_COPY_DEST;
        cmd->ResourceBarrier(1, &barrier);
#ifndef HOP_COMPONENT_UI_ONLY
        if (geometry) {
            auto color = rtv->GetCPUDescriptorHandleForHeapStart();
            auto z = dsv->GetCPUDescriptorHandleForHeapStart();
            dev->CreateRenderTargetView(back, nullptr, color);
            cmd->OMSetRenderTargets(1, &color, FALSE, &z);
            const float clear[] = {0, 0, 0, 1};
            cmd->ClearRenderTargetView(color, indexed ? retainedScene().clear : clear, 0, nullptr);
            cmd->ClearDepthStencilView(z, D3D12_CLEAR_FLAG_DEPTH, 1, 0, 0, nullptr);
            D3D12_VIEWPORT viewport = {0, 0, float(w), float(h), 0, 1};
            D3D12_RECT scissor = {0, 0, LONG(w), LONG(h)};
            cmd->RSSetViewports(1, &viewport);
            cmd->RSSetScissorRects(1, &scissor);
            cmd->SetGraphicsRootSignature(rootSignature);
            if (indexed)
                drawIndexed();
            else if (n) {
                D3D12_VERTEX_BUFFER_VIEW v = {upload->GetGPUVirtualAddress(), n * 28, 28};
                cmd->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
                cmd->IASetVertexBuffers(0, 1, &v);
                cmd->DrawInstanced(n, 1, 0, 0);
            }
        } else
#endif
        {
            D3D12_TEXTURE_COPY_LOCATION src = {}, dst = {};
            dst.pResource = back;
            src.pResource = upload;
            src.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
            src.PlacedFootprint.Footprint = {format, w, h, 1, pitch};
            cmd->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
        }
        t.StateBefore = t.StateAfter;
        t.StateAfter = D3D12_RESOURCE_STATE_PRESENT;
        cmd->ResourceBarrier(1, &barrier);
        HR(cmd->Close());
        ID3D12CommandList *lists[] = {cmd};
        queue->ExecuteCommandLists(1, lists);
        drop(back);
        HRESULT presented = swap->Present(1, 0);
        if (!sync())
            return false;
        HR(presented);
        return true;
    }
    void close() {
        if (event)
            CloseHandle(event);
        drop(upload);
        drop(depth);
        drop(dsv);
        drop(rtv);
#ifndef HOP_COMPONENT_UI_ONLY
        for (auto &resource : resources)
            drop(resource);
#endif
        drop(transparentPipeline);
        drop(indexedPipeline);
        drop(pipeline);
        drop(rootSignature);
        drop(cmd);
        drop(allocator);
        drop(fence);
        drop(swap);
        drop(queue);
        drop(dev);
    }
};
#undef HR
