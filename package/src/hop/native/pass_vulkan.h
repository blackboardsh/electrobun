// Vulkan 1.1 offscreen passes. The desktop presenter owns the OS surface.
// Each submission completes before reusing mapped data or replacing textures.
#pragma once
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan_core.h>
namespace passgpu {
#include "pass_fields.h"
#include "pass_vertex.h"
#define PASS_FUNCTIONS(F)                                                                                \
    F(AllocateCommandBuffers)                                                                            \
    F(AllocateDescriptorSets) F(AllocateMemory) F(BeginCommandBuffer) F(BindBufferMemory) F(             \
        BindImageMemory) F(CmdBeginRenderPass) F(CmdBindDescriptorSets) F(CmdBindPipeline)               \
        F(CmdBindVertexBuffers) F(CmdBlitImage) F(CmdClearColorImage) F(CmdCopyBufferToImage) F(         \
            CmdCopyImageToBuffer) F(CmdDraw) F(CmdEndRenderPass) F(CmdPipelineBarrier) F(CmdSetScissor)  \
            F(CmdSetViewport) F(CreateBuffer) F(CreateCommandPool) F(CreateDescriptorPool)               \
                F(CreateDescriptorSetLayout) F(CreateDevice) F(CreateFramebuffer)                        \
                    F(CreateGraphicsPipelines) F(CreateImage) F(CreateImageView) F(CreateInstance) F(    \
                        CreatePipelineLayout) F(CreateRenderPass) F(CreateSampler) F(CreateShaderModule) \
                        F(DestroyBuffer) F(DestroyCommandPool) F(DestroyDescriptorPool)                  \
                            F(DestroyDescriptorSetLayout) F(DestroyDevice) F(DestroyFramebuffer) F(      \
                                DestroyImage) F(DestroyImageView) F(DestroyInstance) F(DestroyPipeline)  \
                                F(DestroyPipelineLayout) F(DestroyRenderPass) F(DestroySampler)          \
                                    F(DestroyShaderModule) F(DeviceWaitIdle) F(EndCommandBuffer)         \
                                        F(EnumeratePhysicalDevices) F(FreeMemory)                        \
                                            F(GetBufferMemoryRequirements) F(GetDeviceQueue) F(          \
                                                GetImageMemoryRequirements) F(GetPhysicalDeviceFeatures) \
                                                F(GetPhysicalDeviceMemoryProperties)                     \
                                                    F(GetPhysicalDeviceProperties)                       \
                                                        F(GetPhysicalDeviceQueueFamilyProperties)        \
                                                            F(MapMemory) F(QueueSubmit)                  \
                                                                F(ResetCommandPool)                      \
                                                                    F(ResetDescriptorPool)               \
                                                                        F(UnmapMemory)                   \
                                                                            F(UpdateDescriptorSets)
#define DECLARE(name) static PFN_vk##name vk##name;
PASS_FUNCTIONS(DECLARE)
#undef DECLARE
static bool load() {
#ifdef _WIN32
    static auto lib = LoadLibraryExW(L"vulkan-1.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
#define LOOKUP GetProcAddress
#else
    static auto lib = dlopen("libvulkan.so.1", RTLD_NOW);
#define LOOKUP dlsym
#endif
    if (!lib)
        return false;
#define RESOLVE(name)                                                                                    \
    if (!(vk##name = (PFN_vk##name)LOOKUP(lib, "vk" #name)))                                             \
        return false;
    PASS_FUNCTIONS(RESOLVE)
#undef LOOKUP
#undef RESOLVE
#undef PASS_FUNCTIONS
    return true;
}
#define CHECK(call)                                                                                      \
    do {                                                                                                 \
        VkResult status = (call);                                                                        \
        if (status != VK_SUCCESS) {                                                                      \
            fprintf(stderr, "Thunder pass line %d: %d\n", __LINE__, int(status));                        \
            return false;                                                                                \
        }                                                                                                \
    } while (0)
struct Buffer {
    VkBuffer handle;
    VkDeviceMemory memory;
    void *mapped;
    size_t capacity;
    unsigned stride, a, b, count;
};
struct Image {
    VkImage image;
    VkDeviceMemory memory;
    VkImageView view;
    VkSampler sampler;
    VkFormat format;
    unsigned w, h, d, levels, bytes;
    bool volume, renderable;
};
struct Shader {
    VkShaderModule module;
    VkDescriptorSetLayout layout;
    Field fields[72];
    unsigned outputs, numeric, samplers;
};
struct Program {
    Shader vert, frag;
    VkPipelineLayout layout;
    VkRenderPass pass;
    VkPipeline pipeline;
    VkFormat format;
    unsigned attributes;
};
struct Renderer {
#include "pass_commands.inc"
    VkInstance instance;
    VkPhysicalDevice physical;
    VkDevice dev;
    VkQueue queue;
    VkCommandPool pool;
    VkCommandBuffer cmd;
    VkDescriptorPool sets;
    VkShaderModule triangle;
    Program programs[8];
    Image textures[9];
    Buffer points[8], inputs, readback, staging;
    bool largePoints;
    size_t alignment;
    bool init() {
        if (!load())
            return false;
        VkApplicationInfo ai = {VK_STRUCTURE_TYPE_APPLICATION_INFO};
        ai.apiVersion = VK_API_VERSION_1_1;
        VkInstanceCreateInfo ic = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
        ic.pApplicationInfo = &ai;
        CHECK(vkCreateInstance(&ic, nullptr, &instance));
        VkPhysicalDevice list[16];
        uint32_t n = 16, family = 0;
        CHECK(vkEnumeratePhysicalDevices(instance, &n, list));
        for (unsigned i = 0; i < n && !physical; i++) {
            VkPhysicalDeviceProperties info;
            vkGetPhysicalDeviceProperties(list[i], &info);
            if (info.apiVersion < VK_API_VERSION_1_1)
                continue;
            VkQueueFamilyProperties families[64];
            uint32_t m = 64;
            vkGetPhysicalDeviceQueueFamilyProperties(list[i], &m, families);
            for (unsigned j = 0; j < m; j++)
                if (families[j].queueFlags & VK_QUEUE_GRAPHICS_BIT) {
                    physical = list[i];
                    family = j;
                    alignment = info.limits.minUniformBufferOffsetAlignment;
                    fprintf(stderr, "Thunder programmable Vulkan: %s\n", info.deviceName);
                    break;
                }
        }
        if (!physical)
            return false;
        VkPhysicalDeviceFeatures features = {}, supported;
        vkGetPhysicalDeviceFeatures(physical, &supported);
        largePoints = features.largePoints = supported.largePoints;
        float priority = 1;
        VkDeviceQueueCreateInfo qc = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
        qc.queueFamilyIndex = family;
        qc.queueCount = 1;
        qc.pQueuePriorities = &priority;
        VkDeviceCreateInfo dc = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        dc.pEnabledFeatures = &features;
        dc.queueCreateInfoCount = 1;
        dc.pQueueCreateInfos = &qc;
        CHECK(vkCreateDevice(physical, &dc, nullptr, &dev));
        vkGetDeviceQueue(dev, family, 0, &queue);
        VkCommandPoolCreateInfo pc = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pc.queueFamilyIndex = family;
        CHECK(vkCreateCommandPool(dev, &pc, nullptr, &pool));
        VkCommandBufferAllocateInfo ca = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        ca.commandPool = pool;
        ca.commandBufferCount = 1;
        CHECK(vkAllocateCommandBuffers(dev, &ca, &cmd));
        VkDescriptorPoolSize sizes[] = {{VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 2},
                                        {VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 16}};
        VkDescriptorPoolCreateInfo desc = {VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
        desc.maxSets = 2;
        desc.poolSizeCount = 2;
        desc.pPoolSizes = sizes;
        CHECK(vkCreateDescriptorPool(dev, &desc, nullptr, &sets));
        VkShaderModuleCreateInfo sc = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        sc.codeSize = sizeof(passVertex);
        sc.pCode = passVertex;
        CHECK(vkCreateShaderModule(dev, &sc, nullptr, &triangle));
        return true;
    }
    bool allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags, VkDeviceMemory *out) {
        VkPhysicalDeviceMemoryProperties props;
        vkGetPhysicalDeviceMemoryProperties(physical, &props);
        for (unsigned i = 0; i < props.memoryTypeCount; i++)
            if ((req.memoryTypeBits & (1u << i)) &&
                (props.memoryTypes[i].propertyFlags & flags) == flags) {
                VkMemoryAllocateInfo a = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
                a.allocationSize = req.size;
                a.memoryTypeIndex = i;
                CHECK(vkAllocateMemory(dev, &a, nullptr, out));
                return true;
            }
        return false;
    }
    void freeBuffer(Buffer &b) {
        if (b.mapped)
            vkUnmapMemory(dev, b.memory);
        vkDestroyBuffer(dev, b.handle, nullptr);
        vkFreeMemory(dev, b.memory, nullptr);
        b = {};
    }
    bool buffer(Buffer &b, size_t size, VkBufferUsageFlags usage) {
        if (b.capacity >= size)
            return true;
        freeBuffer(b);
        VkBufferCreateInfo info = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        info.size = size;
        info.usage = usage;
        CHECK(vkCreateBuffer(dev, &info, nullptr, &b.handle));
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(dev, b.handle, &req);
        if (!allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                      &b.memory))
            return false;
        CHECK(vkBindBufferMemory(dev, b.handle, b.memory, 0));
        CHECK(vkMapMemory(dev, b.memory, 0, size, 0, &b.mapped));
        b.capacity = size;
        return true;
    }
    bool begin() {
        CHECK(vkResetCommandPool(dev, pool, 0));
        VkCommandBufferBeginInfo info = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        info.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        CHECK(vkBeginCommandBuffer(cmd, &info));
        return true;
    }
    bool submit() {
        CHECK(vkEndCommandBuffer(cmd));
        VkSubmitInfo s = {VK_STRUCTURE_TYPE_SUBMIT_INFO};
        s.commandBufferCount = 1;
        s.pCommandBuffers = &cmd;
        CHECK(vkQueueSubmit(queue, 1, &s, nullptr));
        CHECK(vkDeviceWaitIdle(dev));
        return true;
    }
    void barrier(Image &t, bool first = false) {
        VkImageMemoryBarrier b = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
        b.srcAccessMask = first ? 0 : VK_ACCESS_MEMORY_WRITE_BIT;
        b.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
        b.oldLayout = first ? VK_IMAGE_LAYOUT_UNDEFINED : VK_IMAGE_LAYOUT_GENERAL;
        b.newLayout = VK_IMAGE_LAYOUT_GENERAL;
        b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        b.image = t.image;
        b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, t.levels, 0, 1};
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                             0, 0, nullptr, 0, nullptr, 1, &b);
    }
    void freeImage(Image &t) {
        vkDestroySampler(dev, t.sampler, nullptr);
        vkDestroyImageView(dev, t.view, nullptr);
        vkDestroyImage(dev, t.image, nullptr);
        vkFreeMemory(dev, t.memory, nullptr);
        t = {};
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
        Image &t = textures[slot];
        freeImage(t);
        t.w = w;
        t.h = h;
        t.d = d;
        t.bytes = bytes;
        t.volume = volume;
        t.renderable = !len;
        t.levels = len || slot == 8 ? 1 : 1 + int(log2(fmax(d, fmax(w, h))));
        t.format = channels == 1   ? VK_FORMAT_R8_UNORM
                   : channels == 2 ? VK_FORMAT_R8G8_UNORM
                                   : VK_FORMAT_R8G8B8A8_UNORM;
        VkImageCreateInfo ci = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
        ci.flags = volume && !len ? VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT : 0;
        ci.imageType = volume ? VK_IMAGE_TYPE_3D : VK_IMAGE_TYPE_2D;
        ci.format = t.format;
        ci.extent = {t.w, t.h, t.d};
        ci.mipLevels = t.levels;
        ci.arrayLayers = 1;
        ci.samples = VK_SAMPLE_COUNT_1_BIT;
        ci.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                   VK_IMAGE_USAGE_SAMPLED_BIT;
        if (!len)
            ci.usage |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
        CHECK(vkCreateImage(dev, &ci, nullptr, &t.image));
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, t.image, &req);
        if (!allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &t.memory))
            return false;
        CHECK(vkBindImageMemory(dev, t.image, t.memory, 0));
        VkImageViewCreateInfo view = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
        view.image = t.image;
        view.viewType = volume ? VK_IMAGE_VIEW_TYPE_3D : VK_IMAGE_VIEW_TYPE_2D;
        view.format = t.format;
        view.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, t.levels, 0, 1};
        CHECK(vkCreateImageView(dev, &view, nullptr, &t.view));
        VkSamplerCreateInfo samp = {VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        samp.magFilter = samp.minFilter = VK_FILTER_LINEAR;
        samp.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR;
        samp.maxLod = t.levels - 1;
        samp.addressModeU = samp.addressModeW = wrap == 1   ? VK_SAMPLER_ADDRESS_MODE_REPEAT
                                                : wrap == 2 ? VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT
                                                            : VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        samp.addressModeV =
            wrap == 1 ? VK_SAMPLER_ADDRESS_MODE_REPEAT : VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        CHECK(vkCreateSampler(dev, &samp, nullptr, &t.sampler));
        if (!begin())
            return false;
        barrier(t, true);
        if (len) {
            if (!buffer(staging, len, VK_BUFFER_USAGE_TRANSFER_SRC_BIT))
                return false;
            memcpy(staging.mapped, data, len);
            VkBufferImageCopy copy = {};
            copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            copy.imageExtent = ci.extent;
            vkCmdCopyBufferToImage(cmd, staging.handle, t.image, VK_IMAGE_LAYOUT_GENERAL, 1, &copy);
        } else {
            VkClearColorValue zero = {};
            vkCmdClearColorImage(cmd, t.image, VK_IMAGE_LAYOUT_GENERAL, &zero, 1, &view.subresourceRange);
        }
        barrier(t);
        return submit();
    }
    void clearPipeline(Program &p) {
        vkDestroyPipeline(dev, p.pipeline, nullptr);
        p.pipeline = nullptr;
        vkDestroyPipelineLayout(dev, p.layout, nullptr);
        p.layout = nullptr;
        vkDestroyRenderPass(dev, p.pass, nullptr);
        p.pass = nullptr;
    }
    void freeShader(Shader &s) {
        vkDestroyShaderModule(dev, s.module, nullptr);
        vkDestroyDescriptorSetLayout(dev, s.layout, nullptr);
        s = {};
    }
    bool shader(Program &p, bool vertex, const uint16_t *text, int len) {
        Module m;
        if (!m.decode(text, len, "TVK1") || m.size % 4 || memcmp(m.data, "\x03\x02\x23\x07", 4))
            return false;
        clearPipeline(p);
        Shader &s = vertex ? p.vert : p.frag;
        freeShader(s);
        s.outputs = m.bytes[4];
        s.numeric = m.bytes[5];
        s.samplers = m.bytes[6];
        if (vertex ? s.outputs != 0 : (s.outputs != 1 && s.outputs != 4))
            return false;
        memcpy(s.fields, m.bytes + 8, m.data - m.bytes - 8);
        VkShaderStageFlags stage = vertex ? VK_SHADER_STAGE_VERTEX_BIT : VK_SHADER_STAGE_FRAGMENT_BIT;
        VkDescriptorSetLayoutBinding bindings[9] = {
            {0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 1, stage, nullptr}};
        unsigned mask = 1;
        for (unsigned i = 0; i < s.numeric + s.samplers; i++) {
            auto &f = s.fields[i];
            if (f.name[31])
                return false;
            if (i < s.numeric) {
                if (f.type < 1 || f.type > 5 || f.offset % 4 ||
                    f.offset > 4096 - 4 * (f.type == 5 ? 1 : f.type))
                    return false;
            } else {
                if ((f.type != 6 && f.type != 7) || f.offset > 8 || (mask & (1u << f.offset)))
                    return false;
                mask |= 1u << f.offset;
                bindings[i - s.numeric + 1] = {f.offset, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1,
                                               stage, nullptr};
            }
        }
        VkDescriptorSetLayoutCreateInfo info = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
        info.bindingCount = 1 + s.samplers;
        info.pBindings = bindings;
        CHECK(vkCreateDescriptorSetLayout(dev, &info, nullptr, &s.layout));
        VkShaderModuleCreateInfo code = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        code.codeSize = m.size;
        code.pCode = (const uint32_t *)m.data;
        CHECK(vkCreateShaderModule(dev, &code, nullptr, &s.module));
        return true;
    }
    bool pipeline(Program &p, Image &t, Buffer *inst) {
        unsigned attrs = inst ? inst->stride * 64 + inst->a * 8 + inst->b : 0;
        if (p.pipeline && t.format == p.format && attrs == p.attributes)
            return true;
        clearPipeline(p);
        p.format = t.format;
        p.attributes = attrs;
        const unsigned outputs = p.frag.outputs;
        if (!p.frag.module || outputs != (t.volume ? 4 : 1) || bool(inst) != bool(p.vert.module))
            return false;
        VkAttachmentDescription attachments[4] = {};
        VkAttachmentReference colors[4] = {};
        VkPipelineColorBlendAttachmentState blends[4] = {};
        for (unsigned i = 0; i < outputs; i++) {
            auto &a = attachments[i];
            a.format = t.format;
            a.samples = VK_SAMPLE_COUNT_1_BIT;
            a.loadOp = inst ? VK_ATTACHMENT_LOAD_OP_LOAD : VK_ATTACHMENT_LOAD_OP_DONT_CARE;
            a.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
            a.initialLayout = a.finalLayout = VK_IMAGE_LAYOUT_GENERAL;
            colors[i] = {i, VK_IMAGE_LAYOUT_GENERAL};
            auto &b = blends[i];
            b.colorWriteMask = 15;
            if (inst) {
                b.blendEnable = VK_TRUE;
                b.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
                b.dstColorBlendFactor = VK_BLEND_FACTOR_ONE;
                b.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
            }
        }
        VkSubpassDescription sub = {};
        sub.colorAttachmentCount = outputs;
        sub.pColorAttachments = colors;
        VkRenderPassCreateInfo rp = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO};
        rp.attachmentCount = outputs;
        rp.pAttachments = attachments;
        rp.subpassCount = 1;
        rp.pSubpasses = &sub;
        CHECK(vkCreateRenderPass(dev, &rp, nullptr, &p.pass));
        VkDescriptorSetLayout layouts[] = {p.frag.layout, p.vert.layout};
        VkPipelineLayoutCreateInfo layout = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
        layout.setLayoutCount = inst ? 2 : 1;
        layout.pSetLayouts = layouts;
        CHECK(vkCreatePipelineLayout(dev, &layout, nullptr, &p.layout));
        VkPipelineShaderStageCreateInfo stages[2] = {};
        for (int i = 0; i < 2; i++) {
            stages[i].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
            stages[i].pName = "main";
        }
        stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
        stages[0].module = inst ? p.vert.module : triangle;
        stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
        stages[1].module = p.frag.module;
        VkPipelineVertexInputStateCreateInfo vi = {
            VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
        VkVertexInputBindingDescription binding = {};
        VkVertexInputAttributeDescription attr[2] = {};
        if (inst) {
            const VkFormat formats[] = {VK_FORMAT_UNDEFINED, VK_FORMAT_R32_SFLOAT,
                                        VK_FORMAT_R32G32_SFLOAT, VK_FORMAT_R32G32B32_SFLOAT,
                                        VK_FORMAT_R32G32B32A32_SFLOAT};
            binding = {0, inst->stride * 4, VK_VERTEX_INPUT_RATE_INSTANCE};
            attr[0] = {0, 0, formats[inst->a], 0};
            attr[1] = {1, 0, formats[inst->b], inst->a * 4};
            vi.vertexBindingDescriptionCount = 1;
            vi.pVertexBindingDescriptions = &binding;
            vi.vertexAttributeDescriptionCount = inst->b ? 2 : 1;
            vi.pVertexAttributeDescriptions = attr;
        }
        VkPipelineInputAssemblyStateCreateInfo ia = {
            VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO};
        ia.topology = inst ? VK_PRIMITIVE_TOPOLOGY_POINT_LIST : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
        VkPipelineViewportStateCreateInfo vp = {VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO};
        vp.viewportCount = vp.scissorCount = 1;
        VkPipelineRasterizationStateCreateInfo rs = {
            VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
        rs.lineWidth = 1;
        VkPipelineMultisampleStateCreateInfo ms = {
            VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO};
        ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
        VkPipelineColorBlendStateCreateInfo blend = {
            VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
        blend.attachmentCount = outputs;
        blend.pAttachments = blends;
        VkDynamicState dynamic[] = {VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR};
        VkPipelineDynamicStateCreateInfo ds = {VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO};
        ds.dynamicStateCount = 2;
        ds.pDynamicStates = dynamic;
        VkGraphicsPipelineCreateInfo pi = {VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
        pi.stageCount = 2;
        pi.pStages = stages;
        pi.pVertexInputState = &vi;
        pi.pInputAssemblyState = &ia;
        pi.pViewportState = &vp;
        pi.pRasterizationState = &rs;
        pi.pMultisampleState = &ms;
        pi.pColorBlendState = &blend;
        pi.pDynamicState = &ds;
        pi.layout = p.layout;
        pi.renderPass = p.pass;
        CHECK(vkCreateGraphicsPipelines(dev, nullptr, 1, &pi, nullptr, &p.pipeline));
        return true;
    }
    bool descriptor(Shader &s, Image &target, VkDescriptorSet &set) {
        VkDescriptorSetAllocateInfo alloc = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
        alloc.descriptorPool = sets;
        alloc.descriptorSetCount = 1;
        alloc.pSetLayouts = &s.layout;
        CHECK(vkAllocateDescriptorSets(dev, &alloc, &set));
        VkDescriptorBufferInfo buf = {inputs.handle, 0, 4096};
        VkDescriptorImageInfo images[8] = {};
        VkWriteDescriptorSet writes[9] = {};
        for (unsigned i = 0; i <= s.samplers; i++) {
            auto &w = writes[i];
            w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            w.dstSet = set;
            w.descriptorCount = 1;
            if (!i) {
                w.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC;
                w.pBufferInfo = &buf;
                continue;
            }
            auto &f = s.fields[s.numeric + i - 1];
            auto v = value(f.name);
            if (!v || v[0] < 0 || v[0] > 7 || v[0] != truncf(v[0]))
                return false;
            auto &t = textures[int(v[0])];
            if (!t.image || &t == &target || t.volume != (f.type == 7))
                return false;
            images[i - 1] = {t.sampler, t.view, VK_IMAGE_LAYOUT_GENERAL};
            w.dstBinding = f.offset;
            w.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
            w.pImageInfo = &images[i - 1];
        }
        vkUpdateDescriptorSets(dev, s.samplers + 1, writes, 0, nullptr);
        return true;
    }
    void mipmaps(Image &t) {
        VkOffset3D prev = {int(t.w), int(t.h), int(t.d)};
        for (unsigned i = 1; i < t.levels; i++) {
            barrier(t);
            VkImageBlit blit = {};
            blit.srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, i - 1, 0, 1};
            blit.dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, i, 0, 1};
            blit.srcOffsets[1] = prev;
            prev = {prev.x > 1 ? prev.x / 2 : 1, prev.y > 1 ? prev.y / 2 : 1,
                    prev.z > 1 ? prev.z / 2 : 1};
            blit.dstOffsets[1] = prev;
            vkCmdBlitImage(cmd, t.image, VK_IMAGE_LAYOUT_GENERAL, t.image, VK_IMAGE_LAYOUT_GENERAL, 1,
                           &blit, VK_FILTER_LINEAR);
        }
        barrier(t);
    }
    bool draw(int slot, int output, int vertices, int count, int source) {
        if (++draws > 12 || output < -1 || output > 7 || source < 0 || source > 7 || vertices < 0 ||
            count < 0)
            return false;
        auto &p = programs[slot];
        auto &t = textures[output < 0 ? 8 : output];
        auto *instanceData = vertices ? &points[source] : nullptr;
        if (!t.image || (t.volume && t.d % 4) || !t.renderable)
            return false;
        if (vertices && (!largePoints || !count || t.volume || unsigned(count) > instanceData->count ||
                         uint64_t(vertices) * count > 4194304))
            return false;
        if (!pipeline(p, t, instanceData) || !begin())
            return false;
        CHECK(vkResetDescriptorPool(dev, sets, 0));
        const unsigned ns = vertices ? 2 : 1, slices = t.volume ? t.d / 4 : 1;
        if (alignment > 4096 || !buffer(inputs, 4096 * slices * ns, VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT))
            return false;
        VkDescriptorSet bindings[2] = {};
        if (!descriptor(p.frag, t, bindings[0]) || (vertices && !descriptor(p.vert, t, bindings[1])))
            return false;
        VkImageView views[256] = {};
        VkFramebuffer frames[64] = {};
        struct Cleanup {
            VkDevice d;
            VkFramebuffer *f;
            VkImageView *v;
            ~Cleanup() {
                for (int i = 0; i < 64 && f[i]; i++)
                    vkDestroyFramebuffer(d, f[i], nullptr);
                for (int i = 0; i < 256 && v[i]; i++)
                    vkDestroyImageView(d, v[i], nullptr);
            }
        } cleanup{dev, frames, views};
        barrier(t);
        VkViewport vp = {0, 0, float(t.w), float(t.h), 0, 1};
        VkRect2D rect = {{0, 0}, {t.w, t.h}};
        vkCmdSetViewport(cmd, 0, 1, &vp);
        vkCmdSetScissor(cmd, 0, 1, &rect);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p.pipeline);
        if (vertices) {
            VkDeviceSize zero = 0;
            vkCmdBindVertexBuffers(cmd, 0, 1, &instanceData->handle, &zero);
        }
        for (unsigned j = 0; j < slices; j++) {
            unsigned offsets[2] = {4096 * j * ns, 4096 * (j * ns + 1)};
            if (!fill(p.frag, t, j * 4, offsets[0]) || (vertices && !fill(p.vert, t, j * 4, offsets[1])))
                return false;
            for (unsigned k = 0; k < p.frag.outputs; k++) {
                VkImageViewCreateInfo vi = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
                vi.image = t.image;
                vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
                vi.format = t.format;
                vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, j * 4 + k, 1};
                CHECK(vkCreateImageView(dev, &vi, nullptr, &views[j * 4 + k]));
            }
            VkFramebufferCreateInfo fb = {VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO};
            fb.renderPass = p.pass;
            fb.attachmentCount = p.frag.outputs;
            fb.pAttachments = views + j * 4;
            fb.width = t.w;
            fb.height = t.h;
            fb.layers = 1;
            CHECK(vkCreateFramebuffer(dev, &fb, nullptr, &frames[j]));
            VkRenderPassBeginInfo rp = {VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};
            rp.renderPass = p.pass;
            rp.framebuffer = frames[j];
            rp.renderArea = rect;
            vkCmdBeginRenderPass(cmd, &rp, VK_SUBPASS_CONTENTS_INLINE);
            vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, p.layout, 0, ns, bindings, ns,
                                    offsets);
            vkCmdDraw(cmd, vertices ? vertices : 3, vertices ? count : 1, 0, 0);
            vkCmdEndRenderPass(cmd);
        }
        mipmaps(t);
        if (output < 0) {
            if (!buffer(readback, t.bytes, VK_BUFFER_USAGE_TRANSFER_DST_BIT))
                return false;
            VkBufferImageCopy copy = {};
            copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            copy.imageExtent = {t.w, t.h, 1};
            vkCmdCopyImageToBuffer(cmd, t.image, VK_IMAGE_LAYOUT_GENERAL, readback.handle, 1, &copy);
        }
        return submit();
    }
    bool instances(int slot, const void *data, int len, int x, int y, int z) {
        auto &b = points[slot];
        if (!buffer(b, len, VK_BUFFER_USAGE_VERTEX_BUFFER_BIT))
            return false;
        memcpy(b.mapped, data, len);
        b.stride = x;
        b.a = y;
        b.b = z;
        b.count = len / (4 * b.stride);
        return true;
    }
    void close() {
        if (dev) {
            vkDeviceWaitIdle(dev);
            vkDestroyDescriptorPool(dev, sets, nullptr);
            for (auto &p : programs) {
                clearPipeline(p);
                freeShader(p.vert);
                freeShader(p.frag);
            }
            for (auto &t : textures)
                freeImage(t);
            for (auto &b : points)
                freeBuffer(b);
            freeBuffer(inputs);
            freeBuffer(staging);
            freeBuffer(readback);
            vkDestroyShaderModule(dev, triangle, nullptr);
            vkDestroyCommandPool(dev, pool, nullptr);
            vkDestroyDevice(dev, nullptr);
        }
        if (instance)
            vkDestroyInstance(instance, nullptr);
    }
};
#undef CHECK
} // namespace passgpu
