/* SPDX-License-Identifier: MIT */
/* clang -O2 -Wall -Werror -I<mesa>/include tests/kosmickrisp/pool-upload.c -o pool-upload
 * Run with an absolute KosmicKrisp dylib path and an isolated cache directory.
 * Record only; trim-upload.c separately checks GPU readback. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <malloc/malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
   fprintf(stderr, "%s: %d\n", #call, r); exit(1); } } while (0)
#define LOAD(get, handle, name) PFN_##name name = (PFN_##name)get(handle, #name); \
   if (!name) { fprintf(stderr, "missing %s\n", #name); exit(1); }
#define INSTANCE(name) LOAD(gipa, instance, name)
#define DEVICE(name) LOAD(vkGetDeviceProcAddr, dev, name)

/* Only the command pool uses these callbacks. After creating the pool and
 * command buffer, the uploader allocates one wrapper per new 128 KiB BO. */
struct counts { unsigned fill, created, live; };

static void *allocate(void *user, size_t size, size_t align, VkSystemAllocationScope scope)
{
   struct counts *counts = user;
   void *p;
   if (posix_memalign(&p, align < sizeof(p) ? sizeof(p) : align, size)) return NULL;
   counts->created++;
   counts->live++;
   return memset(p, counts->fill, size);
}

static void release(void *user, void *p)
{
   struct counts *counts = user;
   if (p) counts->live--;
   free(p);
}

static void *resize(void *user, void *old, size_t size, size_t align, VkSystemAllocationScope scope)
{
   if (!size) { release(user, old); return NULL; }
   void *p = allocate(user, size, align, scope);
   if (old && p) {
      size_t available = malloc_size(old);
      memcpy(p, old, available < size ? available : size);
      release(user, old);
   }
   return p;
}

int main(int argc, char **argv)
{
   if (argc != 2) return 2;
   void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
   if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
   VkResult (*negotiate)(uint32_t *) = (void *)dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
   PFN_vkGetInstanceProcAddr gipa = (void *)dlsym(lib, "vk_icdGetInstanceProcAddr");
   if (!negotiate || !gipa) return 1;
   uint32_t version = 5;
   CHECK(negotiate(&version));
   LOAD(gipa, VK_NULL_HANDLE, vkCreateInstance)
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance instance;
   CHECK(vkCreateInstance(&ici, NULL, &instance));
   INSTANCE(vkEnumeratePhysicalDevices) INSTANCE(vkCreateDevice)
   INSTANCE(vkGetDeviceProcAddr) INSTANCE(vkDestroyInstance)
   uint32_t count = 1;
   VkPhysicalDevice gpu;
   CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
   if (!count) return 1;
   float priority = 1.0f;
   VkDeviceQueueCreateInfo q = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueCount = 1, .pQueuePriorities = &priority };
   VkDeviceCreateInfo d = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &q };
   VkDevice dev;
   CHECK(vkCreateDevice(gpu, &d, NULL, &dev));
   DEVICE(vkCreateBuffer) DEVICE(vkGetBufferMemoryRequirements) DEVICE(vkAllocateMemory)
   DEVICE(vkBindBufferMemory) DEVICE(vkCreateCommandPool) DEVICE(vkAllocateCommandBuffers)
   DEVICE(vkBeginCommandBuffer) DEVICE(vkCmdUpdateBuffer) DEVICE(vkEndCommandBuffer)
   DEVICE(vkResetCommandPool) DEVICE(vkTrimCommandPool) DEVICE(vkDestroyCommandPool)
   DEVICE(vkDestroyBuffer) DEVICE(vkFreeMemory) DEVICE(vkDestroyDevice)
   /* One update shares a BO with the dispatch roots. Test both an ordinary
    * recording and a burst above the old 32-BO retention limit. */
   enum { max_chunks = 80, frames = 20 };
   static uint32_t data[16384];
   VkBufferCreateInfo b = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = sizeof(data) * max_chunks, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
   VkBuffer buffer;
   CHECK(vkCreateBuffer(dev, &b, NULL, &buffer));
   VkMemoryRequirements req;
   vkGetBufferMemoryRequirements(dev, buffer, &req);
   VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = req.size, .memoryTypeIndex = __builtin_ctz(req.memoryTypeBits) };
   VkDeviceMemory mem;
   CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
   CHECK(vkBindBufferMemory(dev, buffer, mem, 0));

   int failed = 0;
   for (int trial = 0; trial < 4; trial++) {
      unsigned chunks = trial < 2 ? 32 : max_chunks;
      unsigned expected = 0;
      struct counts counts = { .fill = (trial & 1) ? 0 : 0xa5 };
      VkAllocationCallbacks cb = { .pUserData = &counts, .pfnAllocation = allocate,
         .pfnReallocation = resize, .pfnFree = release };
      VkCommandPoolCreateInfo pci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
      VkCommandPool pool;
      CHECK(vkCreateCommandPool(dev, &pci, &cb, &pool));
      VkCommandBufferAllocateInfo cai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
         .commandPool = pool, .commandBufferCount = 1 };
      VkCommandBuffer cmd;
      CHECK(vkAllocateCommandBuffers(dev, &cai, &cmd));
      VkCommandBufferBeginInfo begin = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
         .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
      unsigned base = counts.live, start = counts.created;
      for (unsigned n = 0; n < frames + 2; n++) {
         CHECK(vkBeginCommandBuffer(cmd, &begin));
         for (unsigned i = 0; i < chunks; i++)
            vkCmdUpdateBuffer(cmd, buffer, sizeof(data) * i, sizeof(data), data);
         CHECK(vkEndCommandBuffer(cmd));
         if (!n) {
            /* The meta-dispatch roots can span additional BOs. A burst must
             * cross the old cap, then reuse its actual first-frame footprint. */
            expected = counts.created - start;
            failed |= chunks == 32 ? expected != 17 : expected <= 32 || expected >= chunks;
         }
         if (n == frames - 1) {
            CHECK(vkResetCommandPool(dev, pool, VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT));
            printf("pool-upload: fill=%02x, %u creations/%d recordings, %u retained after release\n",
                   counts.fill, counts.created - start, frames, counts.live - base);
            failed |= counts.created - start != expected || counts.live != base;
            start = counts.created;
         } else {
            CHECK(vkResetCommandPool(dev, pool, 0));
            failed |= counts.live - base != expected;
         }
      }
      failed |= counts.created - start != expected;
      vkTrimCommandPool(dev, pool, 0);
      failed |= counts.live != base;
      vkDestroyCommandPool(dev, pool, &cb);
      failed |= counts.live != 0;
   }
   vkDestroyBuffer(dev, buffer, NULL);
   vkFreeMemory(dev, mem, NULL);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(instance, NULL);
   return failed;
}
