// The X11 display and child window are borrowed from NativeWrapper.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan_core.h>
typedef struct _XDisplay Display;
typedef unsigned long Window, VisualID;
#include <vulkan/vulkan_xlib.h>
#include "shader.inc"

// Resolve the system loader at runtime so cross builds need headers only.
#define FUNCTIONS(F)                                                                                    \
    F(CreateInstance)                                                                                   \
    F(DestroyInstance)                                                                                  \
    F(CreateXlibSurfaceKHR) F(DestroySurfaceKHR) F(EnumeratePhysicalDevices) F(                         \
        GetPhysicalDeviceQueueFamilyProperties) F(GetPhysicalDeviceMemoryProperties)                    \
        F(GetPhysicalDeviceSurfaceSupportKHR) F(GetPhysicalDeviceSurfaceCapabilitiesKHR) F(             \
            GetPhysicalDeviceSurfaceFormatsKHR) F(CreateDevice) F(DestroyDevice) F(GetDeviceQueue)      \
            F(DeviceWaitIdle) F(QueueSubmit) F(CreateCommandPool) F(DestroyCommandPool) F(              \
                AllocateCommandBuffers) F(ResetCommandPool) F(BeginCommandBuffer) F(EndCommandBuffer)   \
                F(CreateSemaphore) F(DestroySemaphore) F(CreateSwapchainKHR) F(DestroySwapchainKHR) F(  \
                    GetSwapchainImagesKHR) F(AcquireNextImageKHR) F(QueuePresentKHR) F(CreateImageView) \
                    F(DestroyImageView) F(CreateImage) F(DestroyImage) F(GetImageMemoryRequirements) F( \
                        BindImageMemory) F(CreateBuffer) F(DestroyBuffer)                               \
                        F(GetBufferMemoryRequirements) F(BindBufferMemory) F(AllocateMemory) F(         \
                            FreeMemory) F(MapMemory) F(UnmapMemory) F(CreateRenderPass)                 \
                            F(DestroyRenderPass) F(CreateFramebuffer) F(DestroyFramebuffer) F(          \
                                CreateShaderModule) F(DestroyShaderModule) F(CreatePipelineLayout)      \
                                F(DestroyPipelineLayout) F(CreateGraphicsPipelines) F(DestroyPipeline)  \
                                    F(CmdPipelineBarrier) F(CmdCopyBufferToImage) F(CmdBeginRenderPass) \
                                        F(CmdEndRenderPass) F(CmdBindPipeline) F(CmdBindVertexBuffers)  \
                                            F(CmdDraw) F(CmdDrawIndexed) F(CmdBindIndexBuffer) F(       \
                                                CmdBindDescriptorSets) F(CreateDescriptorSetLayout)     \
                                                F(DestroyDescriptorSetLayout) F(CreateDescriptorPool)   \
                                                    F(DestroyDescriptorPool) F(AllocateDescriptorSets)  \
                                                        F(FreeDescriptorSets) F(UpdateDescriptorSets)
#define DECL(name) static PFN_vk##name vk##name;
FUNCTIONS(DECL)
#undef DECL
static bool loadVulkan() {
    static void *lib = dlopen("libvulkan.so.1", RTLD_NOW);
    if (!lib) {
        fprintf(stderr, "Thunder: %s\n", dlerror());
        return false;
    }
#define LOAD(name)                                                                                      \
    if (!(vk##name = (PFN_vk##name)dlsym(lib, "vk" #name)))                                             \
        return false;
    FUNCTIONS(LOAD)
#undef LOAD
    return true;
}
#undef FUNCTIONS
#define VK(call)                                                                                        \
    do {                                                                                                \
        VkResult r = (call);                                                                            \
        if (r != VK_SUCCESS) {                                                                          \
            fprintf(stderr, "Thunder Vulkan line %d: %d\n", __LINE__, int(r));                          \
            return false;                                                                               \
        }                                                                                               \
    } while (0)

struct Surface {
    VkInstance instance;
    VkSurfaceKHR surface;
    VkPhysicalDevice physical;
    VkDevice dev;
    VkQueue queue;
    uint32_t family;
    VkCommandPool pool;
    VkCommandBuffer cmd;
    VkSemaphore acquired, complete;
    VkSwapchainKHR swap;
    VkSurfaceFormatKHR format;
    VkExtent2D size;
    VkImage *images, depth;
    VkImageView depthView;
    VkDeviceMemory depthMem, uploadMem;
    VkBuffer upload;
    size_t capacity;
    VkRenderPass pass;
    VkPipelineLayout layout;
    VkPipeline pipeline, indexedPipeline, transparentPipeline;
    VkDescriptorSetLayout textureLayout;
    VkDescriptorPool descriptorPool;
    struct Buffer {
        VkBuffer handle;
        VkDeviceMemory memory;
        VkDescriptorSet descriptor;
    } resources[maxResources + 1];
    bool geometry;

    bool init(void *window, void *display, bool mesh) {
        if (!display || !loadVulkan())
            return false;
        geometry = mesh;
        const char *extensions[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_XLIB_SURFACE_EXTENSION_NAME};
        VkInstanceCreateInfo ic = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
        ic.enabledExtensionCount = 2;
        ic.ppEnabledExtensionNames = extensions;
        VK(vkCreateInstance(&ic, nullptr, &instance));
        VkXlibSurfaceCreateInfoKHR xc = {VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR};
        xc.dpy = (Display *)display;
        xc.window = (Window)window;
        VK(vkCreateXlibSurfaceKHR(instance, &xc, nullptr, &surface));
        uint32_t devices = 16;
        VkPhysicalDevice list[16];
        VK(vkEnumeratePhysicalDevices(instance, &devices, list));
        for (uint32_t i = 0; i < devices && !physical; i++) {
            VkQueueFamilyProperties props[64];
            uint32_t families = 64;
            vkGetPhysicalDeviceQueueFamilyProperties(list[i], &families, props);
            for (uint32_t j = 0; j < families; j++) {
                VkBool32 present = 0;
                VK(vkGetPhysicalDeviceSurfaceSupportKHR(list[i], j, surface, &present));
                if (present && (props[j].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
                    family = j;
                    physical = list[i];
                    break;
                }
            }
        }
        if (!physical)
            return false;
        const float priority = 1;
        VkDeviceQueueCreateInfo qc = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
        qc.queueFamilyIndex = family;
        qc.queueCount = 1;
        qc.pQueuePriorities = &priority;
        const char *extension = VK_KHR_SWAPCHAIN_EXTENSION_NAME;
        VkDeviceCreateInfo dc = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
        dc.queueCreateInfoCount = 1;
        dc.pQueueCreateInfos = &qc;
        dc.ppEnabledExtensionNames = &extension;
        dc.enabledExtensionCount = 1;
        VK(vkCreateDevice(physical, &dc, nullptr, &dev));
        vkGetDeviceQueue(dev, family, 0, &queue);
        VkCommandPoolCreateInfo pc = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pc.queueFamilyIndex = family;
        VK(vkCreateCommandPool(dev, &pc, nullptr, &pool));
        VkCommandBufferAllocateInfo ca = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        ca.commandPool = pool;
        ca.commandBufferCount = 1;
        VK(vkAllocateCommandBuffers(dev, &ca, &cmd));
        VkSemaphoreCreateInfo sc = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
        VK(vkCreateSemaphore(dev, &sc, nullptr, &acquired));
        VK(vkCreateSemaphore(dev, &sc, nullptr, &complete));
        uint32_t formats = 64;
        VkSurfaceFormatKHR choices[64];
        VK(vkGetPhysicalDeviceSurfaceFormatsKHR(physical, surface, &formats, choices));
        for (uint32_t i = 0; i < formats; i++) {
            if (choices[i].format == VK_FORMAT_B8G8R8A8_UNORM ||
                choices[i].format == VK_FORMAT_R8G8B8A8_UNORM) {
                format = choices[i];
                return true;
            }
        }
        fprintf(stderr, "Thunder: X11 surface has no RGBA/BGRA unorm format\n");
        return false;
    }
    bool allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags, VkDeviceMemory *out) {
        VkPhysicalDeviceMemoryProperties p;
        vkGetPhysicalDeviceMemoryProperties(physical, &p);
        for (uint32_t i = 0; i < p.memoryTypeCount; i++) {
            if (!(req.memoryTypeBits & (1u << i)) || (p.memoryTypes[i].propertyFlags & flags) != flags)
                continue;
            VkMemoryAllocateInfo a = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
            a.allocationSize = req.size;
            a.memoryTypeIndex = i;
            VK(vkAllocateMemory(dev, &a, nullptr, out));
            return true;
        }
        return false;
    }
    bool stage(const void *data, size_t bytes) {
        if (!bytes)
            return true;
        if (bytes > capacity) {
            vkDestroyBuffer(dev, upload, nullptr);
            vkFreeMemory(dev, uploadMem, nullptr);
            upload = nullptr;
            uploadMem = nullptr;
            capacity = 0;
            VkBufferCreateInfo b = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
            b.size = bytes;
            b.usage = geometry ? VK_BUFFER_USAGE_VERTEX_BUFFER_BIT : VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
            VK(vkCreateBuffer(dev, &b, nullptr, &upload));
            VkMemoryRequirements req;
            vkGetBufferMemoryRequirements(dev, upload, &req);
            if (!allocate(req,
                          VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                          &uploadMem))
                return false;
            VK(vkBindBufferMemory(dev, upload, uploadMem, 0));
            capacity = bytes;
        }
        void *mapped = nullptr;
        VK(vkMapMemory(dev, uploadMem, 0, bytes, 0, &mapped));
        if (geometry || format.format == VK_FORMAT_R8G8B8A8_UNORM)
            memcpy(mapped, data, bytes);
        else {
            auto dst = (uint8_t *)mapped;
            auto src = (const uint8_t *)data;
            for (size_t i = 0; i < bytes; i += 4) {
                dst[i] = src[i + 2];
                dst[i + 1] = src[i + 1];
                dst[i + 2] = src[i];
                dst[i + 3] = src[i + 3];
            }
        }
        vkUnmapMemory(dev, uploadMem);
        return true;
    }
    bool view(VkImage image, bool z, VkImageView *out) {
        VkImageViewCreateInfo v = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
        v.image = image;
        v.viewType = VK_IMAGE_VIEW_TYPE_2D;
        v.format = z ? VK_FORMAT_D32_SFLOAT : format.format;
        v.subresourceRange = {z ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        VK(vkCreateImageView(dev, &v, nullptr, out));
        return true;
    }
    bool createDescriptors() {
        if (textureLayout)
            return true;
        VkDescriptorSetLayoutBinding binding = {};
        binding.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        binding.descriptorCount = 1;
        binding.stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
        VkDescriptorSetLayoutCreateInfo lc = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
        lc.bindingCount = 1;
        lc.pBindings = &binding;
        VK(vkCreateDescriptorSetLayout(dev, &lc, nullptr, &textureLayout));
        VkDescriptorPoolSize slots = {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, maxResources + 1};
        VkDescriptorPoolCreateInfo pc = {VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
        pc.flags = VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT;
        pc.poolSizeCount = 1;
        pc.pPoolSizes = &slots;
        pc.maxSets = slots.descriptorCount;
        VK(vkCreateDescriptorPool(dev, &pc, nullptr, &descriptorPool));
        return true;
    }

    void releaseResource(unsigned slot) {
        Buffer &b = resources[slot];
        if (!b.handle)
            return;
        if (b.descriptor)
            vkFreeDescriptorSets(dev, descriptorPool, 1, &b.descriptor);
        vkDestroyBuffer(dev, b.handle, nullptr);
        vkFreeMemory(dev, b.memory, nullptr);
        b = {};
    }

    bool prepare(unsigned slot) {
        Buffer &b = resources[slot];
        if (b.handle)
            return true;
        const Resource &r = RetainedScene::slots[slot];
        VkBufferCreateInfo bc = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        bc.size = slot ? r.size() : 4;
        bc.usage = r.indexCount ? VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT
                                : VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        VK(vkCreateBuffer(dev, &bc, nullptr, &b.handle));
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(dev, b.handle, &req);
        if (!allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                      &b.memory))
            return false;
        VK(vkBindBufferMemory(dev, b.handle, b.memory, 0));
        void *dst = nullptr;
        VK(vkMapMemory(dev, b.memory, 0, bc.size, 0, &dst));
        if (slot)
            memcpy(dst, r.data, r.size());
        else
            memset(dst, 255, 4);
        vkUnmapMemory(dev, b.memory);
        if (!r.indexCount) {
            VkDescriptorSetAllocateInfo a = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};
            a.descriptorPool = descriptorPool;
            a.descriptorSetCount = 1;
            a.pSetLayouts = &textureLayout;
            VK(vkAllocateDescriptorSets(dev, &a, &b.descriptor));
            VkDescriptorBufferInfo info = {b.handle, 0, bc.size};
            VkWriteDescriptorSet write = {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstSet = b.descriptor;
            write.descriptorCount = 1;
            write.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            write.pBufferInfo = &info;
            vkUpdateDescriptorSets(dev, 1, &write, 0, nullptr);
        }
        return true;
    }

    void drawIndexed() {
        for (unsigned i = 0; i < retainedScene().count;) {
            const DrawRecord &draw = retainedScene().draws[i];
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS,
                              draw.transparent() ? transparentPipeline : indexedPipeline);
            const Resource &geo = RetainedScene::slots[draw.geometry()];
            VkBuffer buffers[] = {resources[draw.geometry()].handle, upload};
            VkDeviceSize offsets[] = {0, VkDeviceSize(i) * sizeof(draw)};
            vkCmdBindVertexBuffers(cmd, 0, 2, buffers, offsets);
            vkCmdBindIndexBuffer(cmd, buffers[0], geo.bytes, VK_INDEX_TYPE_UINT32);
            vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1,
                                    &resources[draw.texture()].descriptor, 0, nullptr);
            unsigned instances = retainedScene().instances(i);
            vkCmdDrawIndexed(cmd, geo.indexCount, instances, 0, 0, 0);
            i += instances;
        }
    }

    bool createPipeline() {
        if (!createDescriptors())
            return false;
        VkImageCreateInfo d = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
        d.imageType = VK_IMAGE_TYPE_2D;
        d.format = VK_FORMAT_D32_SFLOAT;
        d.extent = {size.width, size.height, 1};
        d.arrayLayers = d.mipLevels = 1;
        d.samples = VK_SAMPLE_COUNT_1_BIT;
        d.usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
        VK(vkCreateImage(dev, &d, nullptr, &depth));
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, depth, &req);
        if (!allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &depthMem))
            return false;
        VK(vkBindImageMemory(dev, depth, depthMem, 0));
        if (!view(depth, true, &depthView))
            return false;
        VkAttachmentDescription attachments[2] = {};
        for (auto &a : attachments) {
            a.samples = VK_SAMPLE_COUNT_1_BIT;
            a.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
            a.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
            a.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        }
        attachments[0].format = format.format;
        attachments[0].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
        attachments[0].finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        attachments[1].format = d.format;
        attachments[1].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        attachments[1].finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
        VkAttachmentReference z = {1, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};
        VkSubpassDescription sub = {};
        sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
        sub.colorAttachmentCount = 1;
        sub.pColorAttachments = &color;
        sub.pDepthStencilAttachment = &z;
        VkRenderPassCreateInfo pc = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO};
        pc.attachmentCount = 2;
        pc.pAttachments = attachments;
        pc.subpassCount = 1;
        pc.pSubpasses = &sub;
        VK(vkCreateRenderPass(dev, &pc, nullptr, &pass));
        VkShaderModuleCreateInfo code = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
        code.pCode = shader;
        code.codeSize = sizeof(shader);
        VkShaderModule module;
        VK(vkCreateShaderModule(dev, &code, nullptr, &module));
        VkPipelineShaderStageCreateInfo stages[2] = {};
        for (auto &s : stages) {
            s.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
            s.module = module;
        }
        stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
        stages[0].pName = "vs";
        stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
        stages[1].pName = "fs";
        VkVertexInputBindingDescription binding = {0, 28, VK_VERTEX_INPUT_RATE_VERTEX};
        VkVertexInputAttributeDescription attr[] = {{0, 0, VK_FORMAT_R32G32B32A32_SFLOAT, 0},
                                                    {1, 0, VK_FORMAT_R32G32B32_SFLOAT, 16}};
        VkPipelineVertexInputStateCreateInfo input = {
            VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
        input.vertexBindingDescriptionCount = 1;
        input.pVertexBindingDescriptions = &binding;
        input.vertexAttributeDescriptionCount = 2;
        input.pVertexAttributeDescriptions = attr;
        VkPipelineInputAssemblyStateCreateInfo assembly = {
            VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO};
        assembly.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
        VkViewport viewport = {0, 0, float(size.width), float(size.height), 0, 1};
        VkRect2D rect = {{0, 0}, size};
        VkPipelineViewportStateCreateInfo vp = {VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO};
        vp.scissorCount = vp.viewportCount = 1;
        vp.pScissors = &rect;
        vp.pViewports = &viewport;
        VkPipelineRasterizationStateCreateInfo raster = {
            VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
        raster.lineWidth = 1;
        VkPipelineMultisampleStateCreateInfo samples = {
            VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO};
        samples.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
        VkPipelineDepthStencilStateCreateInfo depthState = {
            VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO};
        depthState.depthTestEnable = depthState.depthWriteEnable = VK_TRUE;
        depthState.depthCompareOp = VK_COMPARE_OP_LESS;
        VkPipelineColorBlendAttachmentState blend = {};
        blend.colorWriteMask = 15;
        VkPipelineColorBlendStateCreateInfo colors = {
            VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
        colors.attachmentCount = 1;
        colors.pAttachments = &blend;
        VkPipelineLayoutCreateInfo lc = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
        lc.setLayoutCount = 1;
        lc.pSetLayouts = &textureLayout;
        VK(vkCreatePipelineLayout(dev, &lc, nullptr, &layout));
        VkGraphicsPipelineCreateInfo p = {VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
        p.stageCount = 2;
        p.pStages = stages;
        p.pVertexInputState = &input;
        p.pInputAssemblyState = &assembly;
        p.pViewportState = &vp;
        p.pRasterizationState = &raster;
        p.pMultisampleState = &samples;
        p.pDepthStencilState = &depthState;
        p.pColorBlendState = &colors;
        p.layout = layout;
        p.renderPass = pass;
        auto result = vkCreateGraphicsPipelines(dev, nullptr, 1, &p, nullptr, &pipeline);
        vkDestroyShaderModule(dev, module, nullptr);
        VK(result);

        // One immutable mesh and a separate stream of per-object transforms.
        VkVertexInputBindingDescription buffers[] = {
            {0, 44, VK_VERTEX_INPUT_RATE_VERTEX},
            {1, sizeof(DrawRecord), VK_VERTEX_INPUT_RATE_INSTANCE}};
        VkVertexInputAttributeDescription attrs[16] = {{0, 0, VK_FORMAT_R32G32B32_SFLOAT, 0},
                                                       {1, 0, VK_FORMAT_R32G32B32_SFLOAT, 12},
                                                       {2, 0, VK_FORMAT_R32G32B32_SFLOAT, 24},
                                                       {3, 0, VK_FORMAT_R32G32_SFLOAT, 36}};
        for (unsigned i = 0; i < 12; ++i)
            attrs[4 + i] = {4 + i, 1, VK_FORMAT_R32G32B32A32_SFLOAT, 16 * i};
        input.vertexBindingDescriptionCount = 2;
        input.pVertexBindingDescriptions = buffers;
        input.vertexAttributeDescriptionCount = 16;
        input.pVertexAttributeDescriptions = attrs;
        raster.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
        code.pCode = indexedShader;
        code.codeSize = sizeof(indexedShader);
        VK(vkCreateShaderModule(dev, &code, nullptr, &module));
        for (auto &s : stages)
            s.module = module;
        result = vkCreateGraphicsPipelines(dev, nullptr, 1, &p, nullptr, &indexedPipeline);
        if (result == VK_SUCCESS) {
            depthState.depthWriteEnable = VK_FALSE;
            blend.blendEnable = VK_TRUE;
            blend.srcColorBlendFactor = blend.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
            blend.dstColorBlendFactor = blend.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
            result = vkCreateGraphicsPipelines(dev, nullptr, 1, &p, nullptr, &transparentPipeline);
        }
        vkDestroyShaderModule(dev, module, nullptr);
        VK(result);
        return true;
    }
    void discard() {
        vkDestroyPipeline(dev, transparentPipeline, nullptr);
        transparentPipeline = nullptr;
        vkDestroyPipeline(dev, indexedPipeline, nullptr);
        indexedPipeline = nullptr;
        vkDestroyPipeline(dev, pipeline, nullptr);
        pipeline = nullptr;
        vkDestroyPipelineLayout(dev, layout, nullptr);
        layout = nullptr;
        vkDestroyRenderPass(dev, pass, nullptr);
        pass = nullptr;
        vkDestroyImageView(dev, depthView, nullptr);
        depthView = nullptr;
        vkDestroyImage(dev, depth, nullptr);
        depth = nullptr;
        vkFreeMemory(dev, depthMem, nullptr);
        depthMem = nullptr;
        vkDestroySwapchainKHR(dev, swap, nullptr);
        swap = nullptr;
        free(images);
        images = nullptr;
        size = {};
    }
    bool resize(VkExtent2D extent, const VkSurfaceCapabilitiesKHR &caps) {
        discard();
        VkSwapchainCreateInfoKHR c = {VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR};
        c.surface = surface;
        c.minImageCount = caps.minImageCount + 1;
        if (caps.maxImageCount && c.minImageCount > caps.maxImageCount)
            c.minImageCount = caps.maxImageCount;
        c.imageFormat = format.format;
        c.imageColorSpace = format.colorSpace;
        c.imageExtent = extent;
        c.imageArrayLayers = 1;
        c.imageUsage = geometry ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT : VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        if (!(caps.supportedUsageFlags & c.imageUsage))
            return false;
        c.preTransform = caps.currentTransform;
        c.compositeAlpha =
            (VkCompositeAlphaFlagBitsKHR)(caps.supportedCompositeAlpha & -caps.supportedCompositeAlpha);
        c.presentMode = VK_PRESENT_MODE_FIFO_KHR;
        c.clipped = VK_TRUE;
        VK(vkCreateSwapchainKHR(dev, &c, nullptr, &swap));
        uint32_t n = 0;
        VK(vkGetSwapchainImagesKHR(dev, swap, &n, nullptr));
        images = (VkImage *)calloc(n, sizeof(VkImage));
        if (!images)
            return false;
        VK(vkGetSwapchainImagesKHR(dev, swap, &n, images));
        size = extent;
        if (geometry && !createPipeline()) {
            discard();
            return false;
        }
        return true;
    }
    bool transient;
    bool draw(unsigned w, unsigned h, const void *data, unsigned n) {
        if (!w || !h || w > 16384 || h > 16384)
            return false;
        transient = false;
        VkSurfaceCapabilitiesKHR caps;
        VK(vkGetPhysicalDeviceSurfaceCapabilitiesKHR(physical, surface, &caps));
        VkExtent2D extent = caps.currentExtent;
        if (extent.width == UINT32_MAX)
            extent = {w, h};
        if (!extent.width || !extent.height) {
            transient = true;
            return false;
        }
        if (extent.width != size.width || extent.height != size.height)
            if (!resize(extent, caps))
                return false;
        const bool indexed = geometry && retainedScene().active;
        if (indexed) {
            for (unsigned i = 0; i < retainedScene().count; ++i) {
                const DrawRecord &draw = retainedScene().draws[i];
                if (!prepare(draw.geometry()) || !prepare(draw.texture()))
                    return false;
            }
            if (!stage(retainedScene().draws, retainedScene().count * sizeof(DrawRecord)))
                return false;
        } else if (!stage(data, geometry ? n * 28 : size_t(w) * h * 4))
            return false;
        uint32_t index = 0;
        auto result = vkAcquireNextImageKHR(dev, swap, 1000000000ull, acquired, nullptr, &index);
        if (result == VK_ERROR_OUT_OF_DATE_KHR) {
            transient = true;
            discard();
            return false;
        }
        if (result != VK_SUBOPTIMAL_KHR)
            VK(result);
        VkImage image = images[index];
        VK(vkResetCommandPool(dev, pool, 0));
        VkCommandBufferBeginInfo begin = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
        begin.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        VK(vkBeginCommandBuffer(cmd, &begin));
        VkFramebuffer fb = nullptr;
        VkImageView color = nullptr;
        if (geometry) {
            if (!view(image, false, &color))
                return false;
            VkImageView attachments[] = {color, depthView};
            VkFramebufferCreateInfo fc = {VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO};
            fc.renderPass = pass;
            fc.attachmentCount = 2;
            fc.pAttachments = attachments;
            fc.width = size.width;
            fc.height = size.height;
            fc.layers = 1;
            VK(vkCreateFramebuffer(dev, &fc, nullptr, &fb));
            VkClearValue clear[2] = {};
            if (indexed)
                memcpy(clear[0].color.float32, retainedScene().clear, sizeof(retainedScene().clear));
            else
                clear[0].color.float32[3] = 1;
            clear[1].depthStencil.depth = 1;
            VkRenderPassBeginInfo info = {VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};
            info.renderPass = pass;
            info.framebuffer = fb;
            info.renderArea.extent = size;
            info.clearValueCount = 2;
            info.pClearValues = clear;
            vkCmdBeginRenderPass(cmd, &info, VK_SUBPASS_CONTENTS_INLINE);
            if (indexed)
                drawIndexed();
            else if (n) {
                vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
                VkDeviceSize offset = 0;
                vkCmdBindVertexBuffers(cmd, 0, 1, &upload, &offset);
                vkCmdDraw(cmd, n, 1, 0, 0);
            }
            vkCmdEndRenderPass(cmd);
        } else {
            VkImageMemoryBarrier b = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
            b.image = image;
            b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
            b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
            b.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 0, 0, nullptr, 0, nullptr, 1, &b);
            VkBufferImageCopy copy = {};
            copy.bufferRowLength = w;
            copy.bufferImageHeight = h;
            copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            copy.imageExtent = {w < size.width ? w : size.width, h < size.height ? h : size.height, 1};
            vkCmdCopyBufferToImage(cmd, upload, image, b.newLayout, 1, &copy);
            b.oldLayout = b.newLayout;
            b.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
            b.srcAccessMask = b.dstAccessMask;
            b.dstAccessMask = 0;
            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 0, nullptr, 1, &b);
        }
        VK(vkEndCommandBuffer(cmd));
        VkPipelineStageFlags stageMask = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
        VkSubmitInfo s = {VK_STRUCTURE_TYPE_SUBMIT_INFO};
        s.waitSemaphoreCount = s.commandBufferCount = s.signalSemaphoreCount = 1;
        s.pWaitSemaphores = &acquired;
        s.pWaitDstStageMask = &stageMask;
        s.pCommandBuffers = &cmd;
        s.pSignalSemaphores = &complete;
        VK(vkQueueSubmit(queue, 1, &s, nullptr));
        VkPresentInfoKHR present = {VK_STRUCTURE_TYPE_PRESENT_INFO_KHR};
        present.waitSemaphoreCount = present.swapchainCount = 1;
        present.pWaitSemaphores = &complete;
        present.pSwapchains = &swap;
        present.pImageIndices = &index;
        result = vkQueuePresentKHR(queue, &present);
        VK(vkDeviceWaitIdle(dev));
        vkDestroyFramebuffer(dev, fb, nullptr);
        vkDestroyImageView(dev, color, nullptr);
        if (result == VK_ERROR_OUT_OF_DATE_KHR || result == VK_SUBOPTIMAL_KHR) {
            transient = true;
            discard();
            return result == VK_SUBOPTIMAL_KHR;
        }
        VK(result);
        return true;
    }
    void close() {
        if (dev) {
            vkDeviceWaitIdle(dev);
            discard();
            for (unsigned i = 0; i <= maxResources; ++i)
                releaseResource(i);
            vkDestroyDescriptorPool(dev, descriptorPool, nullptr);
            vkDestroyDescriptorSetLayout(dev, textureLayout, nullptr);
            vkDestroyBuffer(dev, upload, nullptr);
            vkFreeMemory(dev, uploadMem, nullptr);
            vkDestroySemaphore(dev, complete, nullptr);
            vkDestroySemaphore(dev, acquired, nullptr);
            vkDestroyCommandPool(dev, pool, nullptr);
            vkDestroyDevice(dev, nullptr);
        }
        if (surface)
            vkDestroySurfaceKHR(instance, surface, nullptr);
        if (instance)
            vkDestroyInstance(instance, nullptr);
        *this = {};
    }
};
#undef VK
