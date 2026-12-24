/* SPDX-License-Identifier: MIT */
/* Build as tests/moltenvk/shader-activity.c with the same generated headers.
 * Run with a private HOME, MESA_SHADER_CACHE_DISABLE=true, no archive and
 * the driver dylib as the sole argument. The old driver fails the depth sweep. */
#define main unused_activity_main
#include "../moltenvk/shader-activity.c"
#undef main

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { puts(dlerror()); return 1; }
    VkResult (*negotiate)(uint32_t *) =
        (void *)dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
    uint32_t version = 7;
    if (!negotiate || negotiate(&version)) return 1;
    gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
    if (!gipa) return 1;
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    CHECK(((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(&ici, NULL, &instance), "instance");
    uint32_t count = 1;
    ((PFN_vkEnumeratePhysicalDevices)gipa(instance, "vkEnumeratePhysicalDevices"))(instance, &count, &gpu);
    if (!count) return 1;
    PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr = (PFN_vkGetDeviceProcAddr)gipa(instance, "vkGetDeviceProcAddr");
    VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE };
    float priority = 1;
    VkDeviceQueueCreateInfo qi = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, 0, 1, &priority };
    VkDeviceCreateInfo di = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &f13, 0, 1, &qi };
    CHECK(((PFN_vkCreateDevice)gipa(instance, "vkCreateDevice"))(gpu, &di, NULL, &device), "device");
    LOAD(vkCreateShaderModule) LOAD(vkCreatePipelineLayout) LOAD(vkCreateGraphicsPipelines) LOAD(vkDestroyPipeline)
    VkPipelineLayoutCreateInfo li = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO };
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(device, &li, NULL, &layout), "layout");
    VkShaderModule vs = make_module(spv_fw_vert, sizeof(spv_fw_vert));
    VkShaderModule fs = make_module(spv_fw_frag, sizeof(spv_fw_frag));
    VkPipelineShaderStageCreateInfo stages[] = {
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main" },
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_FRAGMENT_BIT, fs, "main" } };
    VkFormat colors[] = { VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_R8G8B8A8_UNORM };
    VkPipelineRenderingCreateInfo render = { VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, NULL, 0, 2, colors, VK_FORMAT_D32_SFLOAT };
    VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, NULL, 0, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
    VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, NULL, 0, 1, NULL, 1, NULL };
    VkPipelineRasterizationStateCreateInfo rs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 };
    VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, NULL, 0, VK_SAMPLE_COUNT_1_BIT };
    VkPipelineDepthStencilStateCreateInfo depth = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO, .depthTestEnable = VK_TRUE };
    VkPipelineColorBlendAttachmentState writes[2] = { { .colorWriteMask = 15 }, { .colorWriteMask = 15 } };
    VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, NULL, 0, VK_FALSE, 0, 2, writes };
    VkDynamicState dyn[] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo ds = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, NULL, 0, 2, dyn };
    VkGraphicsPipelineCreateInfo info = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, &render, 0, 2, stages, &vi, &ia, NULL, &vp, &rs, &ms, &depth, &cb, &ds, layout };
    VkPipeline pipeline;
    mark();
    CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &info, NULL, &pipeline), "first");
    vkDestroyPipeline(device, pipeline, NULL);
    expect("first pair of libraries and render PSO", 3, 3);
    mark();
    uint64_t cached = A->pipelines_cached;
    for (int i = 1; i < 16; i++) {
        depth.depthCompareOp = (VkCompareOp)(i & 7);
        depth.depthWriteEnable = i >> 3;
        CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &info, NULL, &pipeline), "depth change");
        vkDestroyPipeline(device, pipeline, NULL);
    }
    if (A->pipelines_cached != cached) FAIL("depth sweep used whole-shader cache");
    expect("15 different static depth states, identical Metal render PSO", 0, 0);
    mark();
    colors[1] = VK_FORMAT_B8G8R8A8_UNORM;
    CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &info, NULL, &pipeline), "format change");
    vkDestroyPipeline(device, pipeline, NULL);
    expect("changed second attachment must build another PSO", 1, 1);
    PFN_vkDestroyShaderModule destroy = (PFN_vkDestroyShaderModule)vkGetDeviceProcAddr(device, "vkDestroyShaderModule");
    destroy(device, vs, NULL);
    destroy(device, fs, NULL);
    ((PFN_vkDestroyPipelineLayout)vkGetDeviceProcAddr(device, "vkDestroyPipelineLayout"))(device, layout, NULL);
    ((PFN_vkDestroyDevice)vkGetDeviceProcAddr(device, "vkDestroyDevice"))(device, NULL);
    ((PFN_vkDestroyInstance)gipa(instance, "vkDestroyInstance"))(instance, NULL);
    return failures != 0;
}
