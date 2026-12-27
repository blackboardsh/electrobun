// Programmable Thunder passes. Guests supply Metal source and named uniforms.
// Textures, pipelines and command buffers stay owned by this scene.
namespace full {
struct Texture {
    id<MTLTexture> image;
    id<MTLSamplerState> sampler;
    unsigned bytes;
};
struct Program {
    id<MTLFunction> vertex, fragment;
    id<MTLRenderPipelineState> pipeline;
    MTLRenderPipelineReflection *reflection;
    MTLPixelFormat format;
    bool volume;
    unsigned layout;
};
struct Instance {
    id<MTLBuffer> buffer;
    int count, stride, a, b;
    unsigned layout() const { return stride * 64 + a * 8 + b; }
};
struct Uniform {
    NSString *name;
    float data[4];
};
struct Context {
    Texture textures[8];
    Program programs[8];
    Instance instances[8];
    Uniform values[256];
    unsigned uniforms, ops, draws, uploads;
    int width, height;
    id<MTLCommandBuffer> cmd;
    id<CAMetalDrawable> drawable;
    id<MTLFunction> triangle;
    bool presented, profile;
    void close() { *this = {}; }
    void begin(int w, int h) {
        width = w;
        height = h;
        clearFrame();
    }
    // A sleeping scene has no next begin() to relinquish these references.
    // Keep its textures, pipelines and imported buffers alive.
    void clearFrame() {
        cmd = nil;
        drawable = nil;
        presented = false;
        for (unsigned i = 0; i < uniforms; ++i)
            values[i].name = nil;
        uniforms = ops = draws = uploads = 0;
    }
    bool start() {
        if (!metalScene().queue || !triangle || width < 1 || height < 1 || width > 2048 || height > 2048)
            return false;
        cmd = [metalScene().queue commandBuffer];
        for (int i = 0; i < 8; i++) {
            auto image = textures[i].image;
            if (image && image.textureType == MTLTextureType2D &&
                (image.width != width || image.height != height))
                if (!texture(i, width, height, 1, 4, nullptr, 0, false))
                    return false;
        }
        return cmd != nil;
    }
    bool texture(int slot, int w, int h, int d, int mode, const void *data, int len, bool volume) {
        int channels = mode % 8, wrap = mode / 8;
        if (w < 1 || h < 1 || d < 1 || (volume && (w > 256 || h > 256 || d > 256)) ||
            (channels != 1 && channels != 2 && channels != 4) || wrap < 0 || wrap > 2)
            return false;
        unsigned bytes = w * h * d * channels, total = bytes;
        for (int i = 0; i < 8; i++)
            if (i != slot)
                total += textures[i].bytes;
        if (total > 64 * 1024 * 1024 || (len && len != bytes))
            return false;
        auto desc = [MTLTextureDescriptor new];
        desc.pixelFormat = channels == 1   ? MTLPixelFormatR8Unorm
                           : channels == 2 ? MTLPixelFormatRG8Unorm
                                           : MTLPixelFormatRGBA8Unorm;
        desc.textureType = volume ? MTLTextureType3D : MTLTextureType2D;
        desc.width = w;
        desc.height = h;
        desc.depth = d;
        desc.mipmapLevelCount = len ? 1 : 1 + int(log2(fmax(d, fmax(w, h))));
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (!len)
            desc.storageMode = MTLStorageModePrivate;
        auto image = [metalScene().layer.device newTextureWithDescriptor:desc];
        if (!image)
            return false;
        if (len)
            [image replaceRegion:MTLRegionMake3D(0, 0, 0, w, h, d)
                     mipmapLevel:0
                           slice:0
                       withBytes:data
                     bytesPerRow:w * channels
                   bytesPerImage:w * h * channels];
        auto state = [MTLSamplerDescriptor new];
        state.minFilter = state.magFilter = MTLSamplerMinMagFilterLinear;
        if (!len)
            state.mipFilter = MTLSamplerMipFilterLinear;
        state.sAddressMode = state.rAddressMode = wrap == 1   ? MTLSamplerAddressModeRepeat
                                                  : wrap == 2 ? MTLSamplerAddressModeMirrorRepeat
                                                              : MTLSamplerAddressModeClampToEdge;
        state.tAddressMode = wrap == 1 ? MTLSamplerAddressModeRepeat : MTLSamplerAddressModeClampToEdge;
        textures[slot] = {image, [metalScene().layer.device newSamplerStateWithDescriptor:state], bytes};
        return textures[slot].sampler != nil;
    }
    bool shader(int op, int slot, NSString *text) {
        NSError *error = nil;
        id<MTLLibrary> lib = [metalScene().layer.device newLibraryWithSource:text options:nil error:&error];
        if (!lib) {
            NSLog(@"Thunder shader %d: %@", slot, error);
            return false;
        }
        auto fn = [lib newFunctionWithName:@"main0"];
        if (!fn || fn.functionType != (op == 6 ? MTLFunctionTypeVertex : MTLFunctionTypeFragment))
            return false;
        auto &p = programs[slot];
        if (op == 6)
            p.vertex = fn;
        else
            p.fragment = fn;
        p.pipeline = nil;
        p.reflection = nil;
        return true;
    }
    bool pipeline(Program &p, MTLPixelFormat format, bool volume, const Instance *points) {
        unsigned layout = points ? points->layout() : 0;
        if (p.pipeline && p.volume == volume && p.format == format && p.layout == layout)
            return true;
        auto desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = points ? p.vertex : triangle;
        desc.fragmentFunction = p.fragment;
        if (!desc.vertexFunction || !desc.fragmentFunction)
            return false;
        for (int i = 0; i < (volume ? 4 : 1); i++)
            desc.colorAttachments[i].pixelFormat = format;
        if (points) {
            auto attrs = [MTLVertexDescriptor vertexDescriptor];
            attrs.layouts[1].stride = 4 * points->stride;
            attrs.layouts[1].stepFunction = MTLVertexStepFunctionPerInstance;
            MTLVertexFormat types[] = {MTLVertexFormatInvalid, MTLVertexFormatFloat,
                                       MTLVertexFormatFloat2, MTLVertexFormatFloat3,
                                       MTLVertexFormatFloat4};
            for (int i = 0; i < (points->b ? 2 : 1); i++) {
                attrs.attributes[i].bufferIndex = 1;
                attrs.attributes[i].offset = i ? 4 * points->a : 0;
                attrs.attributes[i].format = types[i ? points->b : points->a];
            }
            desc.vertexDescriptor = attrs;
            auto attachment = desc.colorAttachments[0];
            attachment.blendingEnabled = YES;
            attachment.sourceRGBBlendFactor = attachment.sourceAlphaBlendFactor =
                MTLBlendFactorSourceAlpha;
            attachment.destinationRGBBlendFactor = attachment.destinationAlphaBlendFactor =
                MTLBlendFactorOne;
        }
        NSError *error = nil;
        MTLRenderPipelineReflection *reflection = nil;
        p.pipeline = [metalScene().layer.device newRenderPipelineStateWithDescriptor:desc
                                                                options:MTLPipelineOptionBindingInfo |
                                                                        MTLPipelineOptionBufferTypeInfo
                                                             reflection:&reflection
                                                                  error:&error];
        if (!p.pipeline) {
            NSLog(@"Thunder pipeline: %@", error);
            return false;
        }
        p.reflection = reflection;
        p.volume = volume;
        p.format = format;
        p.layout = layout;
        return true;
    }
    const float *value(NSString *name) {
        for (unsigned i = uniforms; i > 0; --i)
            if ([values[i - 1].name isEqualToString:name])
                return values[i - 1].data;
        return nullptr;
    }
    bool bind(id<MTLRenderCommandEncoder> enc, NSArray<id<MTLBinding>> *args, bool vertex,
              id<MTLTexture> target, int slice) {
        for (id<MTLBinding> binding in args) {
            if (!binding.used)
                continue;
            if (binding.type == MTLBindingTypeBuffer) {
                id<MTLBufferBinding> arg = (id<MTLBufferBinding>)binding;
                if (vertex && arg.index == 1)
                    continue;
                if (arg.index != 0 || !arg.bufferStructType || !arg.bufferDataSize ||
                    arg.bufferDataSize > 4096)
                    return false;
                alignas(16) unsigned char bytes[4096] = {};
                for (MTLStructMember *m in arg.bufferStructType.members) {
                    float automatic[4] = {};
                    const float *v = value(m.name);
                    if ([m.name isEqualToString:@"slice"]) {
                        automatic[0] = slice;
                        v = automatic;
                    }
                    if ([m.name isEqualToString:@"resolution"]) {
                        automatic[0] = target.width;
                        automatic[1] = target.height;
                        v = automatic;
                    }
                    if ([m.name isEqualToString:@"texel"]) {
                        automatic[0] = 1.f / target.width;
                        automatic[1] = 1.f / target.height;
                        automatic[2] = 1.f / target.depth;
                        v = automatic;
                    }
                    if (!v)
                        continue;
                    int integer = 0;
                    const void *src = v;
                    unsigned n = 0;
                    switch (m.dataType) {
                    case MTLDataTypeFloat:
                        n = 4;
                        break;
                    case MTLDataTypeFloat2:
                        n = 8;
                        break;
                    case MTLDataTypeFloat3:
                        n = 12;
                        break;
                    case MTLDataTypeFloat4:
                        n = 16;
                        break;
                    case MTLDataTypeInt:
                        if (v[0] < -2147483648.f || v[0] >= 2147483648.f)
                            return false;
                        integer = int(v[0]);
                        src = &integer;
                        n = 4;
                        break;
                    default:
                        return false;
                    }
                    if (m.offset > arg.bufferDataSize || n > arg.bufferDataSize - m.offset)
                        return false;
                    memcpy(bytes + m.offset, src, n);
                }
                if (vertex)
                    [enc setVertexBytes:bytes length:arg.bufferDataSize atIndex:0];
                else
                    [enc setFragmentBytes:bytes length:arg.bufferDataSize atIndex:0];
            } else if (binding.type == MTLBindingTypeTexture) {
                id<MTLTextureBinding> arg = (id<MTLTextureBinding>)binding;
                const float *v = value(arg.name);
                if (!v || v[0] < 0 || v[0] > 7 || truncf(v[0]) != v[0])
                    return false;
                auto &t = textures[int(v[0])];
                if (!t.image || t.image == target || t.image.textureType != arg.textureType ||
                    arg.index >= 8)
                    return false;
                if (vertex) {
                    [enc setVertexTexture:t.image atIndex:arg.index];
                    [enc setVertexSamplerState:t.sampler atIndex:arg.index];
                } else {
                    [enc setFragmentTexture:t.image atIndex:arg.index];
                    [enc setFragmentSamplerState:t.sampler atIndex:arg.index];
                }
            }
        }
        return true;
    }
    bool draw(int slot, int out, int points, int count, int source) {
        if (++draws > 12 || out < -1 || out > 7 || source < 0 || source > 7)
            return false;
        if (out < 0 && !drawable) {
            metalScene().layer.drawableSize = CGSizeMake(width, height);
            drawable = [metalScene().layer nextDrawable];
        }
        id<MTLTexture> target = out < 0 ? drawable.texture : textures[out].image;
        if (!target)
            return false;
        const bool volume = target.textureType == MTLTextureType3D;
        auto &p = programs[slot];
        auto &item = instances[source];
        if (volume && target.depth % 4)
            return false;
        if (points && (volume || points < 1 || count < 1 || count > item.count ||
                       int64_t(points) * count > 4194304))
            return false;
        if (!pipeline(p, target.pixelFormat, volume, points ? &item : nullptr))
            return false;
        for (unsigned z = 0; z < target.depth; z += 4) {
            auto desc = [MTLRenderPassDescriptor renderPassDescriptor];
            for (int i = 0; i < (volume ? 4 : 1); i++) {
                auto a = desc.colorAttachments[i];
                a.texture = target;
                a.depthPlane = z + i;
                a.loadAction = points ? MTLLoadActionLoad : MTLLoadActionDontCare;
                a.storeAction = MTLStoreActionStore;
            }
            auto enc = [cmd renderCommandEncoderWithDescriptor:desc];
            if (!enc)
                return false;
            [enc setRenderPipelineState:p.pipeline];
            bool ok = bind(enc, p.reflection.fragmentBindings, false, target, z);
            if (ok && points) {
                [enc setVertexBuffer:item.buffer offset:0 atIndex:1];
                ok = bind(enc, p.reflection.vertexBindings, true, target, z);
                if (ok)
                    [enc drawPrimitives:MTLPrimitiveTypePoint
                            vertexStart:0
                            vertexCount:points
                          instanceCount:count];
            } else if (ok)
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            if (!ok)
                return false;
        }
        if (out >= 0 && target.mipmapLevelCount > 1) {
            auto blit = [cmd blitCommandEncoder];
            [blit generateMipmapsForTexture:target];
            [blit endEncoding];
        }
        return true;
    }
    bool encode(int op, int slot, const void *data, int len, float x, float y, float z, float w) {
        if (++ops > 256 || slot < 0 || slot > 7 || len < 0)
            return false;
        if (op == 0 || op == 3 || op == 6) {
            if (len > 65536 || !len || (op == 3 && len > 96))
                return false;
            NSString *text = [[NSString alloc] initWithBytes:data
                                                      length:len * 2
                                                    encoding:NSUTF16LittleEndianStringEncoding];
            if (!text)
                return false;
            if (op != 3)
                return shader(op, slot, text);
            values[uniforms++] = {text, {x, y, z, w}};
            return true;
        }
        if (op == 5) {
            if (drawable) {
                if (profile)
                    fprintf(stderr, "Thunder submission %.6f\n", CACurrentMediaTime());
                [cmd presentDrawable:drawable];
            }
            [cmd commit];
            presented = true;
            return true;
        }
        if (op == 1 || op == 7) {
            uploads += len;
            if (uploads > 8388608)
                return false;
        }
        const float args[] = {x, y, z, w};
        for (auto f : args)
            if (f < -4194304 || f > 4194304 || truncf(f) != f)
                return false;
        if (op == 1)
            return texture(slot, x, y, z, w, data, len, true);
        if (op == 2)
            return texture(slot, width, height, 1, 4, nullptr, 0, false);
        if (op == 4)
            return draw(slot, x, y, z, w);
        if (op == 7) {
            int stride = x, a = y, b = z;
            if (a < 1 || a > 4 || b < 0 || b > 4 || stride < a + b || stride > 63 || !len ||
                len % (4 * stride))
                return false;
            auto buffer = [metalScene().layer.device newBufferWithBytes:data
                                                    length:len
                                                   options:MTLResourceStorageModeShared];
            if (!buffer)
                return false;
            instances[slot] = {buffer, len / (4 * stride), stride, a, b};
            return true;
        }
        return false;
    }
};
static Context contexts[sceneSlots];
} // namespace full
extern "C" bool thunderPass(int op, int slot, const void *data, int len, float x, float y, float z,
                            float w) {
    auto &ctx = full::contexts[currentSlot];
    if ((!ctx.ops && !ctx.start()) || !ctx.encode(op, slot, data, len, x, y, z, w)) {
        fprintf(stderr, "Thunder pass rejected op=%d slot=%d\n", op, slot);
        return false;
    }
    return true;
}
