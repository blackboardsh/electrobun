// Use Windows' D3D11On12 translation layer on the presenter's D3D12
// queue for render-to-volume views, mip generation and point expansion.
#pragma once
#include <d3d11on12.h>
#define HR(call)                                                                                         \
    do {                                                                                                 \
        HRESULT hr = (call);                                                                             \
        if (FAILED(hr)) {                                                                                \
            fprintf(stderr, "Thunder D3D11On12 line %d: %08lx\n", __LINE__, (unsigned long)hr);          \
            return false;                                                                                \
        }                                                                                                \
    } while (0)
namespace passgpu {
#include "pass_fields.h"
struct Image {
    ID3D11Resource *image;
    ID3D11ShaderResourceView *view;
    ID3D11SamplerState *sampler;
    DXGI_FORMAT format;
    unsigned w, h, d, bytes;
    bool volume, renderable;
    void close() {
        drop(view);
        drop(sampler);
        drop(image);
        *this = {};
    }
};
struct Shader {
    Field fields[72];
    unsigned outputs, numeric, samplers;
    ID3DBlob *code;
    ID3D11VertexShader *vs;
    ID3D11PixelShader *ps;
    void close() {
        drop(vs);
        drop(ps);
        drop(code);
        *this = {};
    }
};
struct Program {
    Shader vert, frag;
};
struct Instance {
    ID3D11Buffer *buffer;
    unsigned stride, a, b, count;
};
struct Renderer {
    ID3D11Device *dev;
    ID3D11DeviceContext *ctx;
    ID3D11VertexShader *triangle;
    ID3D11GeometryShader *sprites;
    ID3D11RasterizerState *raster;
    ID3D11BlendState *add;
    ID3D11Texture2D *staging;
    ID3D11Buffer *constants[3];
    decltype(&D3DCompile) compile;
    Instance points[8];
    Program programs[8];
    Image textures[9];
    struct {
        void *mapped;
        size_t capacity;
    } readback, inputs;
    alignas(16) uint8_t block[4096];
#include "pass_commands.inc"
    bool build(const char *text, size_t len, const char *profile, ID3DBlob **code) {
        ID3DBlob *errors = nullptr;
        auto result = compile(text, len, nullptr, nullptr, nullptr, "main", profile,
                              D3DCOMPILE_OPTIMIZATION_LEVEL1, 0, code, &errors);
        if (FAILED(result) && errors)
            fprintf(stderr, "Thunder shader: %.800s\n", (char *)errors->GetBufferPointer());
        drop(errors);
        return SUCCEEDED(result);
    }
    bool init(Surface &surface) {
        if (!surface.dev || !surface.queue)
            return false;
        static auto dll = LoadLibraryExW(L"d3d11.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        static auto compiler =
            LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!dll || !compiler)
            return false;
        auto create = (decltype(&D3D11On12CreateDevice))GetProcAddress(dll, "D3D11On12CreateDevice");
        compile = (decltype(compile))GetProcAddress(compiler, "D3DCompile");
        if (!compile || !create)
            return false;
        IUnknown *queues[] = {surface.queue};
        HR(create(surface.dev, 0, nullptr, 0, queues, 1, 0, &dev, &ctx, nullptr));
        inputs.mapped = block;
        const char *vs = "float4 main(uint id:SV_VertexID):SV_Position{return "
                         "float4(float2((id<<1)&2,id&2)*2-1,0,1);}";
        ID3DBlob *code = nullptr;
        if (!build(vs, strlen(vs), "vs_5_0", &code))
            return false;
        auto status =
            dev->CreateVertexShader(code->GetBufferPointer(), code->GetBufferSize(), nullptr, &triangle);
        drop(code);
        HR(status);
        const char *gs = R"(
 cbuffer Screen:register(b0){float2 resolution;};
 struct Point{float4 color:TEXCOORD0;float size:TEXCOORD1;float4 pos:SV_Position;};
 struct Vertex{float4 color:TEXCOORD0;float2 uv:TEXCOORD1;float4 pos:SV_Position;};
 [maxvertexcount(4)] void main(point Point p[1], inout TriangleStream<Vertex> stream){
 if(p[0].pos.w<=0||p[0].color.w<=0)return;
 [unroll]for(uint i=0;i<4;++i){
 Vertex v;v.uv=float2(i&1,i>>1);v.color=p[0].color;v.pos=p[0].pos;
 v.pos.y=-v.pos.y;
 v.pos.xy+=(2*v.uv-1)*p[0].size*v.pos.w/resolution;stream.Append(v);}
 })";
        if (!build(gs, strlen(gs), "gs_5_0", &code))
            return false;
        status =
            dev->CreateGeometryShader(code->GetBufferPointer(), code->GetBufferSize(), nullptr, &sprites);
        drop(code);
        HR(status);
        D3D11_RASTERIZER_DESC rd = {};
        rd.FillMode = D3D11_FILL_SOLID;
        rd.CullMode = D3D11_CULL_NONE;
        rd.DepthClipEnable = TRUE;
        HR(dev->CreateRasterizerState(&rd, &raster));
        D3D11_BLEND_DESC blend = {};
        auto &b = blend.RenderTarget[0];
        b.BlendEnable = TRUE;
        b.SrcBlend = D3D11_BLEND_SRC_ALPHA;
        b.DestBlend = D3D11_BLEND_ONE;
        b.BlendOp = b.BlendOpAlpha = D3D11_BLEND_OP_ADD;
        b.SrcBlendAlpha = D3D11_BLEND_ZERO;
        b.DestBlendAlpha = D3D11_BLEND_ONE;
        b.RenderTargetWriteMask = 15;
        HR(dev->CreateBlendState(&blend, &add));
        D3D11_BUFFER_DESC cb = {};
        cb.ByteWidth = 4096;
        cb.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        for (auto &buf : constants)
            HR(dev->CreateBuffer(&cb, nullptr, &buf));
        fprintf(stderr, "Thunder programmable D3D11On12\n");
        return true;
    }
    bool texture(unsigned slot, int w, int h, int d, int mode, const void *data, unsigned len,
                 bool volume) {
        int channels = mode % 8, wrap = mode / 8;
        if (w < 1 || h < 1 || d < 1 || (volume && (w > 256 || h > 256 || d > 256)) ||
            (channels != 1 && channels != 2 && channels != 4) || wrap < 0 || wrap > 2)
            return false;
        unsigned bytes = w * h * d * channels, total = bytes;
        for (int i = 0; i < 8; i++)
            if (i != slot)
                total += textures[i].bytes;
        if (total > 96 * 1024 * 1024 || (len && len != bytes))
            return false;
        auto &t = textures[slot];
        t.close();
        t.w = w;
        t.h = h;
        t.d = d;
        t.volume = volume;
        t.bytes = bytes;
        t.renderable = !len;
        t.format = channels == 1   ? DXGI_FORMAT_R8_UNORM
                   : channels == 2 ? DXGI_FORMAT_R8G8_UNORM
                                   : DXGI_FORMAT_R8G8B8A8_UNORM;
        D3D11_SAMPLER_DESC samp = {};
        samp.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        samp.MaxLOD = D3D11_FLOAT32_MAX;
        samp.MaxAnisotropy = 1;
        samp.ComparisonFunc = D3D11_COMPARISON_NEVER;
        samp.AddressU = samp.AddressW = wrap == 1   ? D3D11_TEXTURE_ADDRESS_WRAP
                                        : wrap == 2 ? D3D11_TEXTURE_ADDRESS_MIRROR
                                                    : D3D11_TEXTURE_ADDRESS_CLAMP;
        samp.AddressV = wrap == 1 ? D3D11_TEXTURE_ADDRESS_WRAP : D3D11_TEXTURE_ADDRESS_CLAMP;
        HR(dev->CreateSamplerState(&samp, &t.sampler));
        UINT flags = D3D11_BIND_SHADER_RESOURCE | (len ? 0 : D3D11_BIND_RENDER_TARGET);
        bool mip = !len && slot != 8;
        if (volume) {
            D3D11_TEXTURE3D_DESC desc = {};
            desc.Width = w;
            desc.Height = h;
            desc.Depth = d;
            desc.Format = t.format;
            desc.MipLevels = mip ? 0 : 1;
            desc.BindFlags = flags;
            desc.MiscFlags = mip ? D3D11_RESOURCE_MISC_GENERATE_MIPS : 0;
            D3D11_SUBRESOURCE_DATA src = {data, unsigned(w * channels), unsigned(w * h * channels)};
            ID3D11Texture3D *im = nullptr;
            HR(dev->CreateTexture3D(&desc, len ? &src : nullptr, &im));
            t.image = im;
        } else {
            D3D11_TEXTURE2D_DESC desc = {};
            desc.Width = w;
            desc.Height = h;
            desc.Format = t.format;
            desc.MipLevels = mip ? 0 : 1;
            desc.ArraySize = 1;
            desc.SampleDesc.Count = 1;
            desc.BindFlags = flags;
            desc.MiscFlags = mip ? D3D11_RESOURCE_MISC_GENERATE_MIPS : 0;
            ID3D11Texture2D *im = nullptr;
            HR(dev->CreateTexture2D(&desc, nullptr, &im));
            t.image = im;
            if (slot == 8) {
                drop(staging);
                desc.Usage = D3D11_USAGE_STAGING;
                desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                desc.BindFlags = 0;
                HR(dev->CreateTexture2D(&desc, nullptr, &staging));
                auto next = realloc(readback.mapped, bytes);
                if (!next)
                    return false;
                readback = {next, bytes};
            } else {
                ID3D11RenderTargetView *view = nullptr;
                HR(dev->CreateRenderTargetView(im, nullptr, &view));
                float clear[4] = {};
                ctx->ClearRenderTargetView(view, clear);
                drop(view);
            }
        }
        HR(dev->CreateShaderResourceView(t.image, nullptr, &t.view));
        return true;
    }
    bool shader(Program &p, bool vertex, const uint16_t *text, int len) {
        Module m;
        if (!m.decode(text, len, "TDX1"))
            return false;
        auto &s = vertex ? p.vert : p.frag;
        s.close();
        s.outputs = m.bytes[4];
        s.numeric = m.bytes[5];
        s.samplers = m.bytes[6];
        if (vertex ? s.outputs != 0 : (s.outputs != 1 && s.outputs != 4))
            return false;
        memcpy(s.fields, m.bytes + 8, m.data - m.bytes - 8);
        for (unsigned i = 0; i < s.numeric + s.samplers; i++) {
            auto &f = s.fields[i];
            if (f.name[31])
                return false;
            if (i < s.numeric) {
                if (f.type < 1 || f.type > 5 || f.offset % 4 ||
                    f.offset > 4096 - 4 * (f.type == 5 ? 1 : f.type))
                    return false;
            } else if ((f.type != 6 && f.type != 7) || f.offset > 8)
                return false;
        }
        if (!build((const char *)m.data, m.size, vertex ? "vs_5_0" : "ps_5_0", &s.code))
            return false;
        if (vertex) {
            HR(dev->CreateVertexShader(s.code->GetBufferPointer(), s.code->GetBufferSize(), nullptr,
                                       &s.vs));
        } else {
            HR(dev->CreatePixelShader(s.code->GetBufferPointer(), s.code->GetBufferSize(), nullptr,
                                      &s.ps));
        }
        return true;
    }
    bool instances(int slot, const void *data, int len, int x, int y, int z) {
        auto &b = points[slot];
        drop(b.buffer);
        D3D11_BUFFER_DESC desc = {};
        desc.ByteWidth = len;
        desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
        D3D11_SUBRESOURCE_DATA src = {data, 0, 0};
        HR(dev->CreateBuffer(&desc, &src, &b.buffer));
        b.stride = 4 * x;
        b.a = y;
        b.b = z;
        b.count = len / b.stride;
        return true;
    }
    bool bind(Shader &s, Image &target, bool vertex) {
        for (unsigned i = 0; i < s.samplers; i++) {
            auto &f = s.fields[s.numeric + i];
            auto v = value(f.name);
            if (!v || *v < 0 || *v > 7 || *v != truncf(*v))
                return false;
            auto &t = textures[int(*v)];
            if (!t.image || &t == &target || t.volume != (f.type == 7))
                return false;
            if (vertex) {
                ctx->VSSetShaderResources(f.offset, 1, &t.view);
                ctx->VSSetSamplers(f.offset, 1, &t.sampler);
            } else {
                ctx->PSSetShaderResources(f.offset, 1, &t.view);
                ctx->PSSetSamplers(f.offset, 1, &t.sampler);
            }
        }
        return true;
    }
    bool draw(int slot, int output, int vertices, int count, int source) {
        if (++draws > 12 || output < -1 || output > 7 || source < 0 || source > 7 || vertices < 0 ||
            count < 0)
            return false;
        auto &p = programs[slot];
        auto &t = textures[output < 0 ? 8 : output];
        if (!p.frag.ps || !t.image || (t.volume && t.d % 4) || !t.renderable ||
            p.frag.outputs != (t.volume ? 4 : 1))
            return false;
        ctx->ClearState();
        ctx->RSSetState(raster);
        D3D11_VIEWPORT vp = {0, 0, float(t.w), float(t.h), 0, 1};
        ctx->RSSetViewports(1, &vp);
        ctx->PSSetShader(p.frag.ps, nullptr, 0);
        ctx->PSSetConstantBuffers(0, 1, constants);
        if (!bind(p.frag, t, false))
            return false;
        if (vertices) {
            auto &b = points[source];
            if (!p.vert.vs || !count || t.volume || unsigned(count) > b.count ||
                uint64_t(vertices) * count > 4194304 || !bind(p.vert, t, true))
                return false;
            const DXGI_FORMAT formats[] = {DXGI_FORMAT_UNKNOWN, DXGI_FORMAT_R32_FLOAT,
                                           DXGI_FORMAT_R32G32_FLOAT, DXGI_FORMAT_R32G32B32_FLOAT,
                                           DXGI_FORMAT_R32G32B32A32_FLOAT};
            D3D11_INPUT_ELEMENT_DESC attrs[] = {
                {"TEXCOORD", 0, formats[b.a], 0, 0, D3D11_INPUT_PER_INSTANCE_DATA, 1},
                {"TEXCOORD", 1, formats[b.b], 0, b.a * 4, D3D11_INPUT_PER_INSTANCE_DATA, 1}};
            ID3D11InputLayout *layout = nullptr;
            HR(dev->CreateInputLayout(attrs, b.b ? 2 : 1, p.vert.code->GetBufferPointer(),
                                      p.vert.code->GetBufferSize(), &layout));
            ctx->IASetInputLayout(layout);
            drop(layout);
            UINT offset = 0;
            ctx->IASetVertexBuffers(0, 1, &b.buffer, &b.stride, &offset);
            ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_POINTLIST);
            ctx->VSSetShader(p.vert.vs, nullptr, 0);
            ctx->VSSetConstantBuffers(0, 1, constants + 1);
            ctx->GSSetShader(sprites, nullptr, 0);
            ctx->GSSetConstantBuffers(0, 1, constants + 2);
            ctx->OMSetBlendState(add, nullptr, 0xffffffff);
            float dimensions[1024] = {float(t.w), float(t.h)};
            ctx->UpdateSubresource(constants[2], 0, nullptr, dimensions, 0, 0);
            if (!fill(p.vert, t, 0, 0))
                return false;
            ctx->UpdateSubresource(constants[1], 0, nullptr, block, 0, 0);
        } else {
            ctx->VSSetShader(triangle, nullptr, 0);
            ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        }
        for (unsigned j = 0; j < t.d; j += 4) {
            if (!fill(p.frag, t, j, 0))
                return false;
            ctx->UpdateSubresource(constants[0], 0, nullptr, block, 0, 0);
            struct Targets {
                ID3D11RenderTargetView *v[4];
                ~Targets() {
                    for (auto &r : v)
                        drop(r);
                }
            } targets = {};
            for (unsigned k = 0; k < p.frag.outputs; k++) {
                D3D11_RENDER_TARGET_VIEW_DESC desc = {};
                desc.Format = t.format;
                if (t.volume) {
                    desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE3D;
                    desc.Texture3D.FirstWSlice = j + k;
                    desc.Texture3D.WSize = 1;
                } else
                    desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
                HR(dev->CreateRenderTargetView(t.image, &desc, &targets.v[k]));
            }
            ctx->OMSetRenderTargets(p.frag.outputs, targets.v, nullptr);
            if (vertices)
                ctx->DrawInstanced(vertices, count, 0, 0);
            else
                ctx->Draw(3, 0);
        }
        ctx->ClearState();
        if (output >= 0)
            ctx->GenerateMips(t.view);
        else {
            ctx->CopyResource(staging, t.image);
            D3D11_MAPPED_SUBRESOURCE map = {};
            HR(ctx->Map(staging, 0, D3D11_MAP_READ, 0, &map));
            for (unsigned y = 0; y < t.h; y++)
                memcpy((uint8_t *)readback.mapped + y * t.w * 4, (uint8_t *)map.pData + y * map.RowPitch,
                       t.w * 4);
            ctx->Unmap(staging, 0);
        }
        return true;
    }
    void close() {
        if (ctx) {
            ctx->ClearState();
            ctx->Flush();
        }
        for (auto &t : textures)
            t.close();
        for (auto &p : programs) {
            p.vert.close();
            p.frag.close();
        }
        for (auto &b : points)
            drop(b.buffer);
        for (auto &c : constants)
            drop(c);
        drop(staging);
        drop(sprites);
        drop(triangle);
        drop(raster);
        drop(add);
        drop(ctx);
        drop(dev);
        free(readback.mapped);
    }
};
} // namespace passgpu
#undef HR
