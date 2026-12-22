// Optional loader. No Vulkan instance extensions or ray tracing features required.
#define BVH_VK_FUNCS(X)                                                                                \
    X(CreateInstance)                                                                                  \
    X(DestroyInstance) X(EnumeratePhysicalDevices) X(GetPhysicalDeviceProperties)                      \
        X(GetPhysicalDeviceQueueFamilyProperties) X(GetPhysicalDeviceMemoryProperties) X(CreateDevice) \
            X(DestroyDevice) X(GetDeviceQueue) X(CreateCommandPool) X(DestroyCommandPool)              \
                X(AllocateCommandBuffers) X(ResetCommandPool) X(CreateShaderModule)                    \
                    X(DestroyShaderModule) X(CreateDescriptorSetLayout) X(DestroyDescriptorSetLayout)  \
                        X(CreatePipelineLayout) X(DestroyPipelineLayout) X(CreateComputePipelines)     \
                            X(DestroyPipeline) X(CreateDescriptorPool) X(DestroyDescriptorPool)        \
                                X(AllocateDescriptorSets) X(UpdateDescriptorSets) X(CreateBuffer)      \
                                    X(GetBufferMemoryRequirements) X(AllocateMemory)                   \
                                        X(BindBufferMemory) X(MapMemory) X(UnmapMemory) X(FreeMemory)  \
                                            X(DestroyBuffer) X(BeginCommandBuffer) X(CmdBindPipeline)  \
                                                X(CmdBindDescriptorSets) X(CmdDispatch)                \
                                                    X(CmdPipelineBarrier) X(EndCommandBuffer)          \
                                                        X(QueueSubmit) X(QueueWaitIdle)
struct Compute {
#define DECLARE_BVH(name) PFN_vk##name name;
    BVH_VK_FUNCS(DECLARE_BVH)
#undef DECLARE_BVH
    void *lib;
    VkInstance instance;
    VkPhysicalDevice gpu;
    VkDevice dev;
    VkQueue queue;
    VkCommandPool pool;
    VkCommandBuffer cmd;
    VkShaderModule module;
    VkDescriptorSetLayout layout;
    VkPipelineLayout pipelineLayout;
    VkPipeline pipeline;
    VkDescriptorPool descriptors;
    VkDescriptorSet set;
    VkPhysicalDeviceMemoryProperties memory;
    uint32_t maxRange;
    struct Buffer {
        VkBuffer buffer;
        VkDeviceMemory mem;
        void *mapped;
        size_t capacity;
    } tree, data;
    void release(Buffer &b) {
        if (b.mapped)
            UnmapMemory(dev, b.mem);
        if (b.buffer)
            DestroyBuffer(dev, b.buffer, nullptr);
        if (b.mem)
            FreeMemory(dev, b.mem, nullptr);
        b = {};
    }
    bool reserve(Buffer &b, size_t size) {
        if (size > maxRange)
            return false;
        if (b.capacity >= size)
            return true;
        release(b);
        VkBufferCreateInfo info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        info.size = size;
        info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        if (CreateBuffer(dev, &info, nullptr, &b.buffer))
            return false;
        VkMemoryRequirements req;
        GetBufferMemoryRequirements(dev, b.buffer, &req);
        VkMemoryAllocateInfo alloc{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
        alloc.allocationSize = req.size;
        const auto flags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) &&
                (memory.memoryTypes[i].propertyFlags & flags) == flags) {
                alloc.memoryTypeIndex = i;
                if (!AllocateMemory(dev, &alloc, nullptr, &b.mem))
                    break;
            }
        }
        if (!b.mem || BindBufferMemory(dev, b.buffer, b.mem, 0) ||
            MapMemory(dev, b.mem, 0, size, 0, &b.mapped))
            return false;
        b.capacity = size;
        return true;
    }
    int init(const float *, uint32_t, const uint32_t *, uint32_t) {
        lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
        if (!lib)
            return 0;
#define LOAD_BVH(name)                                                                                 \
    if (!(name = (PFN_vk##name)dlsym(lib, "vk" #name)))                                                \
        return 0;
        BVH_VK_FUNCS(LOAD_BVH)
#undef LOAD_BVH
#undef BVH_VK_FUNCS
        VkInstanceCreateInfo ic{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
        if (CreateInstance(&ic, nullptr, &instance))
            return 0;
        VkPhysicalDevice devices[16];
        uint32_t n = 16;
        if (EnumeratePhysicalDevices(instance, &n, devices) < 0)
            return 0;
        uint32_t family = 0;
        for (uint32_t i = 0; i < n && !gpu; i++) {
            VkPhysicalDeviceProperties props;
            GetPhysicalDeviceProperties(devices[i], &props);
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU && !getenv("THUNDER_TEST_SOFTWARE_VK"))
                continue;
            VkQueueFamilyProperties families[64];
            uint32_t count = 64;
            GetPhysicalDeviceQueueFamilyProperties(devices[i], &count, families);
            for (uint32_t j = 0; j < count; j++)
                if (families[j].queueFlags & VK_QUEUE_COMPUTE_BIT) {
                    gpu = devices[i];
                    family = j;
                    maxRange = props.limits.maxStorageBufferRange;
                    break;
                }
        }
        if (!gpu)
            return 0;
        GetPhysicalDeviceMemoryProperties(gpu, &memory);
        float priority = 1;
        VkDeviceQueueCreateInfo qc{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
        qc.queueFamilyIndex = family;
        qc.queueCount = 1;
        qc.pQueuePriorities = &priority;
        VkDeviceCreateInfo dc{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        dc.queueCreateInfoCount = 1;
        dc.pQueueCreateInfos = &qc;
        if (CreateDevice(gpu, &dc, nullptr, &dev))
            return 0;
        GetDeviceQueue(dev, family, 0, &queue);
        VkCommandPoolCreateInfo pc{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pc.queueFamilyIndex = family;
        if (CreateCommandPool(dev, &pc, nullptr, &pool))
            return 0;
        VkCommandBufferAllocateInfo ac{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        ac.commandPool = pool;
        ac.commandBufferCount = 1;
        if (AllocateCommandBuffers(dev, &ac, &cmd))
            return 0;
        static const uint32_t code[] = {
#include "batch.spv.inc"
        };
        VkShaderModuleCreateInfo sc{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        sc.codeSize = sizeof(code);
        sc.pCode = code;
        if (CreateShaderModule(dev, &sc, nullptr, &module))
            return 0;
        VkDescriptorSetLayoutBinding bindings[2] = {};
        for (int i = 0; i < 2; i++)
            bindings[i] = {(uint32_t)i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1,
                           VK_SHADER_STAGE_COMPUTE_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo lc{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
        lc.bindingCount = 2;
        lc.pBindings = bindings;
        if (CreateDescriptorSetLayout(dev, &lc, nullptr, &layout))
            return 0;
        VkPipelineLayoutCreateInfo pl{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
        pl.setLayoutCount = 1;
        pl.pSetLayouts = &layout;
        if (CreatePipelineLayout(dev, &pl, nullptr, &pipelineLayout))
            return 0;
        VkComputePipelineCreateInfo ci{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
        ci.stage = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO};
        ci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        ci.stage.module = module;
        ci.stage.pName = "trace";
        ci.layout = pipelineLayout;
        if (CreateComputePipelines(dev, VK_NULL_HANDLE, 1, &ci, nullptr, &pipeline))
            return 0;
        VkDescriptorPoolSize ds{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2};
        VkDescriptorPoolCreateInfo dp{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
        dp.maxSets = 1;
        dp.poolSizeCount = 1;
        dp.pPoolSizes = &ds;
        if (CreateDescriptorPool(dev, &dp, nullptr, &descriptors))
            return 0;
        VkDescriptorSetAllocateInfo ai{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
        ai.descriptorPool = descriptors;
        ai.descriptorSetCount = 1;
        ai.pSetLayouts = &layout;
        return AllocateDescriptorSets(dev, &ai, &set) ? 0 : THUNDER_VULKAN;
    }
    bool run(const Node *nodes, Batch *io) {
        size_t size = sizeof(Node) * io->end;
        if (!reserve(tree, size) || !reserve(data, sizeof(Batch)))
            return false;
        memcpy(tree.mapped, nodes, size);
        memcpy(data.mapped, io, 16 + 32 * io->count);
        VkDescriptorBufferInfo infos[] = {{tree.buffer, 0, size}, {data.buffer, 0, sizeof(Batch)}};
        VkWriteDescriptorSet writes[2] = {};
        for (uint32_t i = 0; i < 2; i++) {
            auto &w = writes[i];
            w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            w.dstSet = set;
            w.dstBinding = i;
            w.descriptorCount = 1;
            w.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            w.pBufferInfo = infos + i;
        }
        UpdateDescriptorSets(dev, 2, writes, 0, nullptr);
        VkCommandBufferBeginInfo start{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        if (ResetCommandPool(dev, pool, 0) || BeginCommandBuffer(cmd, &start))
            return false;
        CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
        CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipelineLayout, 0, 1, &set, 0,
                              nullptr);
        CmdDispatch(cmd, (io->count + 63) / 64, 1, 1);
        VkMemoryBarrier barrier{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
        barrier.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
        barrier.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
        CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1,
                           &barrier, 0, nullptr, 0, nullptr);
        VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO};
        submit.commandBufferCount = 1;
        submit.pCommandBuffers = &cmd;
        if (EndCommandBuffer(cmd) || QueueSubmit(queue, 1, &submit, VK_NULL_HANDLE) ||
            QueueWaitIdle(queue))
            return false;
        memcpy(io->rays, (char *)data.mapped + 16, 32 * io->count);
        return true;
    }
    void close() {
        if (dev) {
            release(data);
            release(tree);
            DestroyCommandPool(dev, pool, nullptr);
            DestroyDescriptorPool(dev, descriptors, nullptr);
            DestroyPipeline(dev, pipeline, nullptr);
            DestroyPipelineLayout(dev, pipelineLayout, nullptr);
            DestroyDescriptorSetLayout(dev, layout, nullptr);
            DestroyShaderModule(dev, module, nullptr);
            DestroyDevice(dev, nullptr);
        }
        if (instance)
            DestroyInstance(instance, nullptr);
        if (lib)
            dlclose(lib);
    }
};
