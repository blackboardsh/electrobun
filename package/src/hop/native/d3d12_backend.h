// One flip-model swapchain per child HWND. No shared state between windows.
#include <dxgi1_4.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#define HR(call)                                                                                         \
    do {                                                                                                 \
        HRESULT result = (call);                                                                         \
        if (FAILED(result)) {                                                                            \
            fprintf(stderr, "Thunder D3D12 line %d: %08lx\n", __LINE__, (unsigned long)result);          \
            return false;                                                                                \
        }                                                                                                \
    } while (0)
template <class T> static void drop(T *&p) {
    if (p)
        p->Release();
    p = nullptr;
}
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
    ID3D12PipelineState *pipeline;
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
        static auto compiler = LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!dxgi || !d3d || !compiler)
            return false;
        static auto createFactory = (decltype(&CreateDXGIFactory1))GetProcAddress(dxgi, "CreateDXGIFactory1");
        static auto createDevice = (decltype(&D3D12CreateDevice))GetProcAddress(d3d, "D3D12CreateDevice");
        static auto serialize = (decltype(&D3D12SerializeRootSignature))GetProcAddress(d3d, "D3D12SerializeRootSignature");
        static auto compile = (decltype(&D3DCompile))GetProcAddress(compiler, "D3DCompile");
        if (!createFactory || !createDevice || !serialize || !compile)
            return false;
        geometry = mesh;
        IDXGIFactory4 *factory = nullptr;
        HR(createFactory(IID_PPV_ARGS(&factory)));
        if (FAILED(createDevice(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev)))) {
            IDXGIAdapter *warp = nullptr;
            HR(factory->EnumWarpAdapter(IID_PPV_ARGS(&warp)));
            HR(createDevice(warp, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev)));
            drop(warp);
            fprintf(stderr, "Thunder using WARP\n");
        }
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
        HR(factory->CreateSwapChainForHwnd(queue, (HWND)window, &desc, nullptr, nullptr, &chain));
        factory->MakeWindowAssociation((HWND)window, DXGI_MWA_NO_ALT_ENTER);
        HR(chain->QueryInterface(IID_PPV_ARGS(&swap)));
        drop(chain);
        drop(factory);
        if (!mesh)
            return true;
        D3D12_DESCRIPTOR_HEAP_DESC heap = {};
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        heap.NumDescriptors = 1;
        HR(dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&rtv)));
        heap.Type = D3D12_DESCRIPTOR_HEAP_TYPE_DSV;
        HR(dev->CreateDescriptorHeap(&heap, IID_PPV_ARGS(&dsv)));
        D3D12_ROOT_SIGNATURE_DESC signature = {};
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
        HR(compile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr, "vertex", "vs_5_0", 0, 0,
                      &vs, nullptr));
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
        return true;
    }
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
        size_t size = geometry ? n * 28 : size_t(h) * pitch;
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
        HR(cmd->Reset(allocator, pipeline));
        ID3D12Resource *back = nullptr;
        HR(swap->GetBuffer(swap->GetCurrentBackBufferIndex(), IID_PPV_ARGS(&back)));
        D3D12_RESOURCE_BARRIER barrier = {};
        auto &t = barrier.Transition;
        t.pResource = back;
        t.StateBefore = D3D12_RESOURCE_STATE_PRESENT;
        t.StateAfter = geometry ? D3D12_RESOURCE_STATE_RENDER_TARGET : D3D12_RESOURCE_STATE_COPY_DEST;
        cmd->ResourceBarrier(1, &barrier);
        if (geometry) {
            auto color = rtv->GetCPUDescriptorHandleForHeapStart();
            auto z = dsv->GetCPUDescriptorHandleForHeapStart();
            dev->CreateRenderTargetView(back, nullptr, color);
            cmd->OMSetRenderTargets(1, &color, FALSE, &z);
            const float clear[] = {0, 0, 0, 1};
            cmd->ClearRenderTargetView(color, clear, 0, nullptr);
            cmd->ClearDepthStencilView(z, D3D12_CLEAR_FLAG_DEPTH, 1, 0, 0, nullptr);
            D3D12_VIEWPORT viewport = {0, 0, float(w), float(h), 0, 1};
            D3D12_RECT scissor = {0, 0, LONG(w), LONG(h)};
            cmd->RSSetViewports(1, &viewport);
            cmd->RSSetScissorRects(1, &scissor);
            cmd->SetGraphicsRootSignature(rootSignature);
            if (n) {
                D3D12_VERTEX_BUFFER_VIEW v = {upload->GetGPUVirtualAddress(), n * 28, 28};
                cmd->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
                cmd->IASetVertexBuffers(0, 1, &v);
                cmd->DrawInstanced(n, 1, 0, 0);
            }
        } else {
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
