/* SPDX-License-Identifier: MIT */
/* Build like tests/moltenvk/shader-activity.c with the same generated headers.
 * Pass the absolute KosmicKrisp dylib path. Run once with FW_KK_HOT_CACHE=0
 * and once with the default, using a private HOME. No display is needed. */
#define main unused_activity_main
#include "../moltenvk/shader-activity.c"
#undef main
#include <mach/mach.h>

DFN(vkCreateBuffer) DFN(vkGetBufferMemoryRequirements) DFN(vkBindBufferMemory)
DFN(vkMapMemory) DFN(vkUnmapMemory) DFN(vkCmdCopyImageToBuffer)
DFN(vkCmdSetDepthCompareOp) DFN(vkCmdSetStencilCompareMask)
DFN(vkDestroyCommandPool) DFN(vkDestroyPipelineLayout) DFN(vkDestroyShaderModule)
DFN(vkDestroyImageView) DFN(vkDestroyImage) DFN(vkFreeMemory) DFN(vkDestroyBuffer)
DFN(vkDestroyDevice)

enum { width = 256, repeats = 16, rounds = 21 };
static VkDeviceMemory allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags)
{
    VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL,
                                req.size, memory_type(req.memoryTypeBits, flags) };
    VkDeviceMemory mem;
    CHECK(vkAllocateMemory(device, &ai, NULL, &mem), "allocate");
    return mem;
}

static int compare(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

/* --burst: retain several completed recordings before resetting them
 * together, then use just one buffer across real allocator sweeps. */
static void report_usage(const char *phase)
{
    PFN_vkGetPhysicalDeviceMemoryProperties2 get =
        (PFN_vkGetPhysicalDeviceMemoryProperties2)gipa(instance, "vkGetPhysicalDeviceMemoryProperties2");
    VkPhysicalDeviceMemoryBudgetPropertiesEXT budget = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT };
    VkPhysicalDeviceMemoryProperties2 props = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2, &budget };
    get(gpu, &props);
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) exit(1);
    printf("%s: heap usage %.2f MiB, task footprint %.2f MiB\n", phase,
           budget.heapUsage[0] / 1048576.0, vm.phys_footprint / 1048576.0);
}

int main(int argc, char **argv)
{
    /* Use --expiry with KEEP_MB=8 and BIG_S=1 to align expiry of eight
     * medium allocators without creating a large system-wide workload. */
    const int expiry = argc == 3 && !strcmp(argv[2], "--expiry");
    const int burst = expiry || (argc == 3 && !strcmp(argv[2], "--burst"));
    if (argc != 2 && !burst) return 2;
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { puts(dlerror()); return 1; }
    VkResult (*negotiate)(uint32_t *) = (void *)dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
    uint32_t version = 7;
    if (!negotiate || negotiate(&version)) return 1;
    gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
    if (!gipa) return 1;
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    CHECK(((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(&ici, NULL, &instance), "instance");
    uint32_t count = 1;
    CHECK(((PFN_vkEnumeratePhysicalDevices)gipa(instance, "vkEnumeratePhysicalDevices"))(instance, &count, &gpu), "gpu");
    if (!count) return 1;
    ((PFN_vkGetPhysicalDeviceMemoryProperties)gipa(instance, "vkGetPhysicalDeviceMemoryProperties"))(gpu, &mem_props);
    PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr = (PFN_vkGetDeviceProcAddr)gipa(instance, "vkGetDeviceProcAddr");
    VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE };
    float priority = 1;
    VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, 0, 1, &priority };
    VkDeviceCreateInfo di = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f13, 0, 1, &qi };
    CHECK(((PFN_vkCreateDevice)gipa(instance, "vkCreateDevice"))(gpu, &di, NULL, &device), "device");
    ((PFN_vkGetDeviceQueue)vkGetDeviceProcAddr(device, "vkGetDeviceQueue"))(device, 0, 0, &queue);
    LOAD(vkCreateShaderModule) LOAD(vkCreatePipelineLayout) LOAD(vkCreateGraphicsPipelines) LOAD(vkDestroyPipeline)
    LOAD(vkCreateImage) LOAD(vkGetImageMemoryRequirements) LOAD(vkAllocateMemory) LOAD(vkBindImageMemory) LOAD(vkCreateImageView)
    LOAD(vkCreateCommandPool) LOAD(vkAllocateCommandBuffers) LOAD(vkBeginCommandBuffer) LOAD(vkEndCommandBuffer)
    LOAD(vkQueueSubmit) LOAD(vkQueueWaitIdle) LOAD(vkCmdPipelineBarrier) LOAD(vkCmdBeginRendering) LOAD(vkCmdEndRendering)
    LOAD(vkCmdBindPipeline) LOAD(vkCmdDraw) LOAD(vkCmdSetViewport) LOAD(vkCmdSetScissor) LOAD(vkResetCommandBuffer)
    LOAD(vkCreateBuffer) LOAD(vkGetBufferMemoryRequirements) LOAD(vkBindBufferMemory) LOAD(vkMapMemory) LOAD(vkUnmapMemory)
    LOAD(vkCmdCopyImageToBuffer) LOAD(vkCmdSetDepthCompareOp) LOAD(vkCmdSetStencilCompareMask)
    LOAD(vkDestroyCommandPool) LOAD(vkDestroyPipelineLayout) LOAD(vkDestroyShaderModule) LOAD(vkDestroyImageView)
    LOAD(vkDestroyImage) LOAD(vkFreeMemory) LOAD(vkDestroyBuffer) LOAD(vkDestroyDevice)

    VkImage images[3];
    VkImageView views[3];
    VkDeviceMemory mem[3];
    VkImageMemoryBarrier barriers[3];
    VkRenderingAttachmentInfo att[3];
    VkFormat formats[3] = { VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_D32_SFLOAT_S8_UINT };
    VkMemoryRequirements req;
    for (unsigned i = 0; i < 3; i++) {
        VkImageCreateInfo ii = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
            .format = formats[i], .extent = {width, 1, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
            .usage = i == 2 ? VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT :
                              VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT };
        CHECK(vkCreateImage(device, &ii, NULL, &images[i]), "image");
        vkGetImageMemoryRequirements(device, images[i], &req);
        mem[i] = allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        CHECK(vkBindImageMemory(device, images[i], mem[i], 0), "bind image");
        VkImageSubresourceRange range = { i == 2 ? VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT :
                                                   VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
        VkImageViewCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = images[i],
            .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = formats[i], .subresourceRange = range };
        CHECK(vkCreateImageView(device, &vi, NULL, &views[i]), "view");
        barriers[i] = (VkImageMemoryBarrier){ .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .dstAccessMask = VK_ACCESS_MEMORY_WRITE_BIT | VK_ACCESS_MEMORY_READ_BIT, .newLayout = VK_IMAGE_LAYOUT_GENERAL,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .image = images[i], .subresourceRange = range };
        att[i] = (VkRenderingAttachmentInfo){ .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = views[i],
            .imageLayout = VK_IMAGE_LAYOUT_GENERAL, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
    }
    att[2].clearValue.depthStencil = (VkClearDepthStencilValue){0.5f, 1};
    VkBuffer buffer;
    VkBufferCreateInfo b = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = width * 4, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
    CHECK(vkCreateBuffer(device, &b, NULL, &buffer), "buffer");
    vkGetBufferMemoryRequirements(device, buffer, &req);
    VkDeviceMemory readback = allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    CHECK(vkBindBufferMemory(device, buffer, readback, 0), "bind buffer");
    void *pixels;
    CHECK(vkMapMemory(device, readback, 0, VK_WHOLE_SIZE, 0, &pixels), "map");
    VkPipelineLayoutCreateInfo li = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO };
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(device, &li, NULL, &layout), "layout");
    VkShaderModule vs = make_module(spv_fw_vert, sizeof(spv_fw_vert));
    VkShaderModule fs = make_module(spv_fw_frag, sizeof(spv_fw_frag));
    VkPipelineShaderStageCreateInfo stages[] = {
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main" },
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_FRAGMENT_BIT, fs, "main" } };
    VkPipelineRenderingCreateInfo pri = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, NULL, 0, 2, formats, formats[2], formats[2] };
    VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, NULL, 0, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
    VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, NULL, 0, 1, NULL, 1, NULL };
    VkPipelineRasterizationStateCreateInfo rs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
    VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, NULL, 0, VK_SAMPLE_COUNT_1_BIT };
    VkPipelineColorBlendAttachmentState blend[2] = { { .colorWriteMask = 15 }, { .colorWriteMask = 15 } };
    VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, NULL, 0, VK_FALSE, 0, 2, blend };
    VkStencilOpState face = { .compareOp = VK_COMPARE_OP_EQUAL, .reference = 0 };
    VkPipelineDepthStencilStateCreateInfo depth = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthTestEnable = VK_TRUE, .stencilTestEnable = VK_TRUE, .front = face, .back = face };
    VkDynamicState dyn[] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR,
        VK_DYNAMIC_STATE_DEPTH_COMPARE_OP, VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK };
    VkPipelineDynamicStateCreateInfo ds = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, NULL, 0, 4, dyn };
    VkGraphicsPipelineCreateInfo info = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, &pri, 0, 2, stages,
        &vi, &ia, NULL, &vp, &rs, &ms, &depth, &cb, &ds, layout };
    VkPipeline pipe;
    CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &info, NULL, &pipe), "pipeline");
    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT };
    VkCommandPool pool;
    CHECK(vkCreateCommandPool(device, &pci, NULL, &pool), "pool");
    VkCommandBufferAllocateInfo cai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    enum { batch = 8 };
    /* Keep submitting after each expiry sweep to catch stalls displaced
     * into the next recording or GPU wait. Do not time the setup sleep. */
    const unsigned stride = expiry ? 64 : 1;
    const unsigned sweeps = expiry ? 3 * stride : 9;
    VkCommandBuffer cmds[batch], cmd = VK_NULL_HANDLE;
    cai.commandBufferCount = burst ? batch : 1;
    CHECK(vkAllocateCommandBuffers(device, &cai, cmds), "cmd");
    VkCommandBufferBeginInfo begin = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
    VkRenderingInfo ri = { VK_STRUCTURE_TYPE_RENDERING_INFO, NULL, 0, { { 0, 0 }, { width, 1 } }, 1, 0, 2, att, att+2, att+2 };
    VkViewport view = { 0, 0, width, 1, 0, 1 };
    VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd };
    uint64_t times[rounds];
    uint64_t grow_ns = 0, warm_ns = 0, max_reset = 0;
    uint64_t max_light = 0, total_light = 0, first_regrow = 0, max_regrow = 0;
    for (unsigned n = 0; n <= (burst ? 2 * batch + sweeps : rounds); n++) {
        const int light = burst && n > batch && n <= batch + sweeps;
        const int regrow = burst && n > batch + sweeps;
        cmd = !burst || !n || light ? cmds[0] : cmds[regrow ? n-batch-sweeps-1 : n-1];
        if (light && (n - batch - 1) % stride == 0) {
            const struct timespec wait = {1, 20000000};
            if (nanosleep(&wait, NULL)) return 1;
        }
        const uint64_t frame_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        CHECK(vkResetCommandBuffer(cmd, 0), "reset");
        const uint64_t reset = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - frame_start;
        if (light && reset > max_reset) max_reset = reset;
        CHECK(vkBeginCommandBuffer(cmd, &begin), "begin");
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 3, barriers);
        vkCmdBeginRendering(cmd, &ri);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
        vkCmdSetViewport(cmd, 0, 1, &view);
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        /* Cold sweep has more masks than cache slots. Then alternate four
         * states. Vertex depth zero passes LESS, stencil one passes mask 0. */
        unsigned loops = !n || light ? 1 : burst ? 128 : repeats;
        for (unsigned j = 0; j < loops; j++) {
            for (unsigned i = 0; i < width; i++) {
                unsigned k = (i + n) & 3;
                VkRect2D rect = {{i, 0}, {1, 1}};
                vkCmdSetScissor(cmd, 0, 1, &rect);
                vkCmdSetDepthCompareOp(cmd, (k & 1) ? VK_COMPARE_OP_GREATER : VK_COMPARE_OP_LESS);
                vkCmdSetStencilCompareMask(cmd, VK_STENCIL_FACE_FRONT_AND_BACK, n ? k >> 1 : i >> 1);
                vkCmdDraw(cmd, 3, 1, 0, 0);
            }
        }
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        if (!burst && n) times[n-1] = elapsed;
        if (burst && n && !light) {
            if (regrow) warm_ns += elapsed;
            else grow_ns += elapsed;
        }
        vkCmdEndRendering(cmd);
        VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, NULL, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT };
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
        VkBufferImageCopy copy = { .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1}, .imageExtent = {width, 1, 1} };
        vkCmdCopyImageToBuffer(cmd, images[0], VK_IMAGE_LAYOUT_GENERAL, buffer, 1, &copy);
        mb.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
        mb.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
        CHECK(vkEndCommandBuffer(cmd), "end");
        CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE), "submit");
        CHECK(vkQueueWaitIdle(queue), "wait");
        const uint64_t full = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - frame_start;
        if (light) {
            total_light += full;
            if (full > max_light) max_light = full;
        } else if (regrow) {
            if (n == batch + sweeps + 1) first_regrow = full;
            if (full > max_regrow) max_regrow = full;
        }
        for (unsigned i = 0; i < width; i++) {
            uint32_t expected = (i+n)%4 == 0 ? 0xff00ff00u : 0;
            uint32_t actual = ((uint32_t *)pixels)[i];
            if (actual != expected) {
                fprintf(stderr, "round %u pixel %u: %08x expected %08x\n", n, i, actual, expected);
                return 1;
            }
        }
        if (burst && n == batch) {
            for (unsigned i = 0; i < batch; i++) CHECK(vkResetCommandBuffer(cmds[i], 0), "return");
            report_usage("returned");
        }
        if (burst && n == batch + sweeps) report_usage("after light work");
    }
    if (burst) {
        report_usage("after second burst");
        printf("burst: pixels ok; first/second draw loops %.3f/%.3f ms total; max light reset %.3f ms\n",
               grow_ns / 1e6, warm_ns / 1e6, max_reset / 1e6);
        printf("reset through GPU idle: %u light max/total %.3f/%.3f ms; regrow first/max %.3f/%.3f ms\n",
               sweeps, max_light / 1e6, total_light / 1e6, first_regrow / 1e6, max_regrow / 1e6);
    } else {
        qsort(times, rounds, sizeof(times[0]), compare);
        printf("depth-reuse: ok, %u draws/round, median record %.3f ms\n", width * repeats, times[rounds/2] / 1e6);
    }
    vkDestroyCommandPool(device, pool, NULL);
    vkDestroyPipeline(device, pipe, NULL);
    vkDestroyPipelineLayout(device, layout, NULL);
    vkDestroyShaderModule(device, vs, NULL);
    vkDestroyShaderModule(device, fs, NULL);
    vkUnmapMemory(device, readback);
    vkDestroyBuffer(device, buffer, NULL);
    vkFreeMemory(device, readback, NULL);
    for (unsigned i = 0; i < 3; i++) {
        vkDestroyImageView(device, views[i], NULL);
        vkDestroyImage(device, images[i], NULL);
        vkFreeMemory(device, mem[i], NULL);
    }
    vkDestroyDevice(device, NULL);
    ((PFN_vkDestroyInstance)gipa(instance, "vkDestroyInstance"))(instance, NULL);
    return 0;
}
