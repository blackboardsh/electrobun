// Shader Model 5 compute, including adapters without DXR.
struct Compute {
    HMODULE d3d, compiler;
    ID3D12Device *device;
    ID3D12CommandQueue *queue;
    ID3D12CommandAllocator *allocator;
    ID3D12GraphicsCommandList *cmd;
    ID3D12RootSignature *root;
    ID3D12PipelineState *pipeline;
    ID3D12Resource *tree, *upload, *data, *readback;
    ID3D12Fence *fence;
    UINT64 serial, capacity;
    HANDLE event;
    template <typename T> static void release(T *p) {
        if (p)
            p->Release();
    }
    void close() {
        release(cmd);
        release(allocator);
        release(queue);
        release(fence);
        release(tree);
        release(upload);
        release(data);
        release(readback);
        release(pipeline);
        release(root);
        release(device);
        if (event)
            CloseHandle(event);
        if (compiler)
            FreeLibrary(compiler);
        if (d3d)
            FreeLibrary(d3d);
    }
    bool buffer(ID3D12Resource **r, UINT64 bytes, D3D12_HEAP_TYPE heap, D3D12_RESOURCE_STATES state) {
        D3D12_HEAP_PROPERTIES props = {};
        props.Type = heap;
        props.CreationNodeMask = props.VisibleNodeMask = 1;
        D3D12_RESOURCE_DESC desc = {};
        desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        desc.Width = bytes;
        desc.Height = desc.DepthOrArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
        desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        if (heap == D3D12_HEAP_TYPE_DEFAULT)
            desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
        return SUCCEEDED(device->CreateCommittedResource(&props, D3D12_HEAP_FLAG_NONE, &desc, state,
                                                         nullptr, IID_PPV_ARGS(r)));
    }
    int init(const float *, uint32_t, const uint32_t *, uint32_t) {
        d3d = LoadLibraryExW(L"d3d12.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        compiler = LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!d3d || !compiler)
            return 0;
        auto create = (decltype(&D3D12CreateDevice))GetProcAddress(d3d, "D3D12CreateDevice");
        auto serialize =
            (decltype(&D3D12SerializeRootSignature))GetProcAddress(d3d, "D3D12SerializeRootSignature");
        auto compile = (decltype(&D3DCompile))GetProcAddress(compiler, "D3DCompile");
        if (!create || !serialize || !compile)
            return 0;
#ifdef THUNDER_TEST_WARP
        IDXGIFactory4 *factory = nullptr;
        IDXGIAdapter *warp = nullptr;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))))
            return 0;
        auto hr = factory->EnumWarpAdapter(IID_PPV_ARGS(&warp));
        release(factory);
        if (FAILED(hr))
            return 0;
        hr = create(warp, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device));
        release(warp);
        if (FAILED(hr))
            return 0;
#else
        if (FAILED(create(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device))))
            return 0;
#endif
        D3D12_COMMAND_QUEUE_DESC q = {};
        q.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
        if (FAILED(device->CreateCommandQueue(&q, IID_PPV_ARGS(&queue))) ||
            FAILED(device->CreateCommandAllocator(q.Type, IID_PPV_ARGS(&allocator))) ||
            FAILED(device->CreateCommandList(0, q.Type, allocator, nullptr, IID_PPV_ARGS(&cmd))) ||
            FAILED(cmd->Close()) ||
            FAILED(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence))))
            return 0;
        event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!event)
            return 0;
        D3D12_ROOT_PARAMETER params[2] = {};
        params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_SRV;
        params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
        params[1].Descriptor.ShaderRegister = 1;
        D3D12_ROOT_SIGNATURE_DESC desc = {};
        desc.NumParameters = 2;
        desc.pParameters = params;
        ID3DBlob *blob = nullptr;
        if (FAILED(serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, nullptr)))
            return 0;
        auto status = device->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(),
                                                  IID_PPV_ARGS(&root));
        blob->Release();
        if (FAILED(status))
            return 0;
        static const char code[] =
#include "batch.hlsl.inc"
            ;
        if (FAILED(compile(code, sizeof(code) - 1, nullptr, nullptr, nullptr, "trace", "cs_5_0", 0, 0,
                           &blob, nullptr)))
            return 0;
        D3D12_COMPUTE_PIPELINE_STATE_DESC ps = {};
        ps.pRootSignature = root;
        ps.CS = {blob->GetBufferPointer(), blob->GetBufferSize()};
        status = device->CreateComputePipelineState(&ps, IID_PPV_ARGS(&pipeline));
        blob->Release();
        if (FAILED(status) ||
            !buffer(&upload, sizeof(Batch), D3D12_HEAP_TYPE_UPLOAD,
                    D3D12_RESOURCE_STATE_GENERIC_READ) ||
            !buffer(&data, sizeof(Batch), D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_COPY_DEST) ||
            !buffer(&readback, sizeof(Batch), D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST))
            return 0;
        return THUNDER_D3D12;
    }
    void transition(D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
        D3D12_RESOURCE_BARRIER b = {};
        b.Transition.pResource = data;
        b.Transition.StateBefore = before;
        b.Transition.StateAfter = after;
        cmd->ResourceBarrier(1, &b);
    }
    static bool write(ID3D12Resource *resource, const void *p, size_t bytes) {
        D3D12_RANGE empty = {};
        void *mapped = nullptr;
        if (FAILED(resource->Map(0, &empty, &mapped)))
            return false;
        memcpy(mapped, p, bytes);
        resource->Unmap(0, nullptr);
        return true;
    }
    bool run(const Node *nodes, Batch *io) {
        size_t size = io->end * sizeof(Node), bytes = io->count * 32;
        if (capacity < size) {
            release(tree);
            tree = nullptr;
            if (!buffer(&tree, size, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ))
                return false;
            capacity = size;
        }
        if (!write(tree, nodes, size) || !write(upload, io, bytes + 16) || FAILED(allocator->Reset()) ||
            FAILED(cmd->Reset(allocator, pipeline)))
            return false;
        cmd->CopyBufferRegion(data, 0, upload, 0, bytes + 16);
        transition(D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        cmd->SetComputeRootSignature(root);
        cmd->SetComputeRootShaderResourceView(0, tree->GetGPUVirtualAddress());
        cmd->SetComputeRootUnorderedAccessView(1, data->GetGPUVirtualAddress());
        cmd->Dispatch((io->count + 63) / 64, 1, 1);
        transition(D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        cmd->CopyBufferRegion(readback, 0, data, 16, bytes);
        transition(D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
        if (FAILED(cmd->Close()))
            return false;
        ID3D12CommandList *lists[] = {cmd};
        queue->ExecuteCommandLists(1, lists);
        if (FAILED(queue->Signal(fence, ++serial)) ||
            FAILED(fence->SetEventOnCompletion(serial, event)) ||
            WaitForSingleObject(event, INFINITE) != WAIT_OBJECT_0 ||
            fence->GetCompletedValue() != serial)
            return false;
        void *mapped = nullptr;
        D3D12_RANGE read = {0, bytes}, empty = {};
        if (FAILED(readback->Map(0, &read, &mapped)))
            return false;
        memcpy(io->rays, mapped, bytes);
        readback->Unmap(0, &empty);
        return true;
    }
};
