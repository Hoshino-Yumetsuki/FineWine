/* SPDX-License-Identifier: MIT */
/* Native check: clang -O1 -I<mesa>/include memory-budget.c -o memory-budget
 * Run with an absolute KosmicKrisp dylib path and an isolated cache directory. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "memory-budget:%d: %s\n", \
    __LINE__, #expr); exit(1); } } while (0)
#define LOAD(name) PFN_##name name = (PFN_##name)gipa(instance, #name); CHECK(name)

enum { MiB = 1024 * 1024, bytes = 32 * MiB };

static uint64_t sample(PFN_vkGetPhysicalDeviceMemoryProperties2 get, VkPhysicalDevice gpu,
                       uint64_t heap, const char *phase)
{
    VkPhysicalDeviceMemoryBudgetPropertiesEXT b = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT };
    VkPhysicalDeviceMemoryProperties2 p = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2, &b };
    memset(b.heapBudget, 0xff, sizeof(b.heapBudget));
    memset(b.heapUsage, 0xff, sizeof(b.heapUsage));
    get(gpu, &p);
    CHECK(p.memoryProperties.memoryHeapCount == 1 && p.memoryProperties.memoryHeaps[0].size == heap);
    CHECK(b.heapBudget[0] && b.heapBudget[0] <= heap);
    CHECK(b.heapBudget[0] >= b.heapUsage[0] || b.heapBudget[0] == heap);
    for (unsigned i = 1; i < VK_MAX_MEMORY_HEAPS; i++) CHECK(!b.heapUsage[i] && !b.heapBudget[i]);
    if (phase) printf("%s: heap %.1f budget %.1f usage %.1f MiB\n", phase,
                      (double)heap / MiB, (double)b.heapBudget[0] / MiB, (double)b.heapUsage[0] / MiB);
    return b.heapUsage[0];
}

static mach_port_urefs_t refs(host_t host)
{
    mach_port_urefs_t n;
    CHECK(mach_port_get_refs(mach_task_self(), host, MACH_PORT_RIGHT_SEND, &n) == KERN_SUCCESS);
    return n;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    VkResult (*negotiate)(uint32_t *) = (void *)dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
    PFN_vkGetInstanceProcAddr gipa = (void *)dlsym(lib, "vk_icdGetInstanceProcAddr");
    uint32_t version = 5;
    CHECK(gipa && negotiate && !negotiate(&version));
    VkInstance instance = VK_NULL_HANDLE;
    LOAD(vkCreateInstance);
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    CHECK(!vkCreateInstance(&ci, NULL, &instance));
    LOAD(vkEnumeratePhysicalDevices); LOAD(vkGetPhysicalDeviceProperties2);
    LOAD(vkGetPhysicalDeviceMemoryProperties2); LOAD(vkCreateDevice); LOAD(vkAllocateMemory);
    LOAD(vkFreeMemory); LOAD(vkDestroyDevice); LOAD(vkDestroyInstance);
    VkPhysicalDevice gpu;
    uint32_t n = 1;
    CHECK(!vkEnumeratePhysicalDevices(instance, &n, &gpu) && n == 1);
    VkPhysicalDeviceMemoryProperties2 p = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2 };
    vkGetPhysicalDeviceMemoryProperties2(gpu, &p);
    CHECK(p.memoryProperties.memoryHeapCount == 1 && p.memoryProperties.memoryTypes[0].heapIndex == 0);
    uint64_t heap = p.memoryProperties.memoryHeaps[0].size;
    VkPhysicalDeviceMaintenance3Properties m3 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES };
    VkPhysicalDeviceMaintenance4Properties m4 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_PROPERTIES, &m3 };
    VkPhysicalDeviceProperties2 props = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &m4 };
    vkGetPhysicalDeviceProperties2(gpu, &props);
    CHECK(m3.maxMemoryAllocationSize >= bytes && m3.maxMemoryAllocationSize <= heap);
    CHECK(m4.maxBufferSize >= bytes && m4.maxBufferSize <= heap);
    float priority = 1;
    VkDeviceQueueCreateInfo q = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount = 1, .pQueuePriorities = &priority };
    VkDeviceCreateInfo d = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &q };
    VkDevice device;
    CHECK(!vkCreateDevice(gpu, &d, NULL, &device));
    uint64_t before = sample(vkGetPhysicalDeviceMemoryProperties2, gpu, heap, "before");
    VkMemoryAllocateInfo ai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = bytes };
    VkDeviceMemory mem;
    CHECK(!vkAllocateMemory(device, &ai, NULL, &mem));
    uint64_t live = sample(vkGetPhysicalDeviceMemoryProperties2, gpu, heap, "allocated");
    vkFreeMemory(device, mem, NULL);
    /* Metal may retire the allocation asynchronously. */
    uint64_t after = sample(vkGetPhysicalDeviceMemoryProperties2, gpu, heap, NULL);
    for (int i = 0; i < 100 && live < after + bytes; i++) {
        usleep(10000);
        after = sample(vkGetPhysicalDeviceMemoryProperties2, gpu, heap, NULL);
    }
    printf("freed: usage %.1f MiB\n", (double)after / MiB);
    CHECK(live >= before + bytes && live >= after + bytes);

    host_t host = mach_host_self();
    mach_port_urefs_t start = refs(host);
    for (int i = 0; i < 128; i++) sample(vkGetPhysicalDeviceMemoryProperties2, gpu, heap, NULL);
    mach_port_urefs_t end = refs(host);
    printf("host send rights: %u -> %u\n", start, end);
    mach_port_deallocate(mach_task_self(), host);
    CHECK(end <= start + 4); /* allow unrelated framework activity, not a leak per sample */
    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    return 0;
}
