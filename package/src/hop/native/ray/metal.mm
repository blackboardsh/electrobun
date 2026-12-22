// Included by thunder.mm. Trusted native applications only, like Metal itself.
#import <Metal/Metal.h>
#include <cmath>
#include <new>
#include "thunder_ray.h"

struct ThunderRayScene {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLAccelerationStructure> mesh, scene;
    id<MTLComputePipelineState> kernel;
    id<MTLBuffer> storage;

    // Each completed build publishes one immutable AS. Keep the previous
    // TLAS until replacement succeeds. Shared ownership extends through wait.
    id<MTLAccelerationStructure> build(MTLAccelerationStructureDescriptor *desc) {
        auto sizes = [device accelerationStructureSizesWithDescriptor:desc];
        auto result = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        auto scratch = [device newBufferWithLength:sizes.buildScratchBufferSize options:MTLResourceStorageModePrivate];
        if (!result || !scratch) return nil;
        auto cmd = [queue commandBuffer];
        auto encoder = [cmd accelerationStructureCommandEncoder];
        if (!encoder) return nil;
        [encoder buildAccelerationStructure:result descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
        [encoder endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd.status == MTLCommandBufferStatusCompleted ? result : nil;
    }
};

static bool thunderRayCapable(id<MTLDevice> d) {
    // A Metal query can run without dedicated traversal hardware.
    return d.supportsRaytracing;
}
static id<MTLDevice> thunderRayDevice() {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (thunderRayCapable(device)) return device;
    for (id<MTLDevice> candidate in MTLCopyAllDevices()) {
        if (thunderRayCapable(candidate)) return candidate;
    }
    return nil;
}
int thunderRayBackend(void) {
    @autoreleasepool {
        auto d = thunderRayDevice();
        if (!d) return THUNDER_NONE;
        return [d supportsFamily:MTLGPUFamilyApple9] ? THUNDER_APPLE9 : THUNDER_METAL;
    }
}
int thunderRaySupported(void) {
    @autoreleasepool { return thunderRayCapable(thunderRayDevice()); }
}

ThunderRayScene *thunderRayCreate(const float *xyz, uint32_t n, const uint32_t *idx, uint32_t m,
                                 const char *msl, uint32_t length) {
    @autoreleasepool {
        auto d = thunderRayDevice();
        if (!thunderRayCapable(d) || !xyz || !idx || !msl || n<3 || n>1048576 ||
            !m || m%3 || m>3145728 || !length || length>1048576) return nullptr;
        for (uint32_t i=0;i<n*3;i++) if (!std::isfinite(xyz[i])) return nullptr;
        for (uint32_t i=0;i<m;i++) if (idx[i]>=n) return nullptr;
        auto source = [[NSString alloc] initWithBytes:msl length:length encoding:NSUTF8StringEncoding];
        if (!source) return nullptr;
        auto options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        options.fastMathEnabled = NO;
        NSError *err = nil;
        auto lib = [d newLibraryWithSource:source options:options error:&err];
        auto fn = [lib newFunctionWithName:@"trace"];
        if (!fn) { NSLog(@"Thunder ray shader: %@",err); return nullptr; }
        MTLComputePipelineReflection *reflection = nil;
        ThunderRayScene s{};
        s.device = d;
        s.queue = [d newCommandQueue];
        s.kernel = [d newComputePipelineStateWithFunction:fn options:MTLPipelineOptionBindingInfo
                                               reflection:&reflection error:&err];
        if (!s.kernel || !s.queue || reflection.bindings.count != 2) return nullptr;
        NSUInteger size = 0;
        bool hasScene = false;
        for (id<MTLBinding> b in reflection.bindings) {
            if (b.index==0 && b.type==MTLBindingTypeInstanceAccelerationStructure) hasScene = true;
            if (b.index==1 && b.type==MTLBindingTypeBuffer) size = ((id<MTLBufferBinding>)b).bufferDataSize;
        }
        if (!hasScene || !size || size>16777216) return nullptr;
        s.storage = [d newBufferWithLength:size options:MTLResourceStorageModeShared];
        auto triangles = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        triangles.vertexBuffer = [d newBufferWithBytes:xyz length:12*n options:MTLResourceStorageModeShared];
        triangles.vertexStride = 12;
        triangles.vertexFormat = MTLAttributeFormatFloat3;
        triangles.indexBuffer = [d newBufferWithBytes:idx length:4*m options:MTLResourceStorageModeShared];
        triangles.indexType = MTLIndexTypeUInt32;
        triangles.triangleCount = m/3;
        triangles.opaque = YES;
        if (!s.storage || !triangles.vertexBuffer || !triangles.indexBuffer) return nullptr;
        auto mesh = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
        mesh.geometryDescriptors = @[triangles];
        s.mesh = s.build(mesh);
        if (!s.mesh) return nullptr;
        void *memory = malloc(sizeof(ThunderRayScene));
        return memory ? new (memory) ThunderRayScene(s) : nullptr;
    }
}

int thunderRayInstances(ThunderRayScene *s, const float *transforms, uint32_t count) {
    @autoreleasepool {
        if (!s || !transforms || !count || count>65536) return 0;
        using Instance = MTLAccelerationStructureInstanceDescriptor;
        auto records = [s->device newBufferWithLength:sizeof(Instance)*count options:MTLResourceStorageModeShared];
        if (!records) return 0;
        auto instances = (Instance *)records.contents;
        for (uint32_t i=0;i<count;i++) {
            const float *p = transforms + i*12;
            for (int j=0;j<12;j++) if (!std::isfinite(p[j])) return 0;
            float det = p[0]*(p[4]*p[8]-p[5]*p[7])-p[3]*(p[1]*p[8]-p[2]*p[7])+p[6]*(p[1]*p[5]-p[2]*p[4]);
            if (!std::isfinite(det) || det==0) return 0;
            auto &instance = instances[i];
            instance = {};
            instance.mask = 255;
            instance.options = MTLAccelerationStructureInstanceOptionOpaque;
            static_assert(sizeof(instance.transformationMatrix) == 48);
            memcpy(&instance.transformationMatrix,p,48);
        }
        auto scene = [MTLInstanceAccelerationStructureDescriptor descriptor];
        scene.instancedAccelerationStructures = @[s->mesh];
        scene.instanceCount = count;
        scene.instanceDescriptorBuffer = records;
        auto next = s->build(scene);
        if (!next) return 0;
        s->scene = next;
        return 1;
    }
}

int thunderRayTransfer(ThunderRayScene *s, void *data, uint32_t length, int upload) {
    if (!s || !data || length!=s->storage.length) return 0;
    if (upload) memcpy(s->storage.contents,data,length);
    else memcpy(data,s->storage.contents,length);
    return 1;
}
int thunderRayDispatch(ThunderRayScene *s, uint32_t threads) {
    @autoreleasepool {
        if (!s || !s->scene || !threads || threads>1048576) return 0;
        auto cmd = [s->queue commandBuffer];
        auto enc = [cmd computeCommandEncoder];
        if (!enc) return 0;
        [enc setComputePipelineState:s->kernel];
        [enc setAccelerationStructure:s->scene atBufferIndex:0];
        [enc useResource:s->mesh usage:MTLResourceUsageRead];
        [enc setBuffer:s->storage offset:0 atIndex:1];
        [enc dispatchThreads:MTLSizeMake(threads,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd.status==MTLCommandBufferStatusCompleted;
    }
}
void thunderRayDestroy(ThunderRayScene *s) {
    if (s) s->~ThunderRayScene();
    free(s);
}
#include "bvh.cpp"
