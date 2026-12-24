/* SPDX-License-Identifier: MIT */
/* clang -O2 -Wall -Werror -I<mesa>/include tests/kosmickrisp/trim-upload.c -o trim-upload
 * Run with an absolute KosmicKrisp dylib path, in an isolated cache directory.
 * No window. Timings include queue completion, not display or frame pacing. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <string.h>
#include <pthread.h>

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
   fprintf(stderr, "%s: %d\n", #call, r); exit(1); } } while (0)
#define LOAD(get, handle, name) PFN_##name name = (PFN_##name)get(handle, #name); \
   if (!name) { fprintf(stderr, "missing %s\n", #name); exit(1); }
#define INSTANCE(name) LOAD(gipa, instance, name)
#define DEVICE(name) LOAD(vkGetDeviceProcAddr, dev, name)

enum { words = 16384, chunks = 24, frames = 120 };
static uint32_t data[words];
static int compare(const void *a, const void *b)
{
   uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
   return (x > y) - (x < y);
}

struct delayed {
   PFN_vkSignalSemaphore signal;
   VkDevice dev;
   VkSemaphoreSignalInfo info;
};

static void *signal_later(void *arg)
{
   struct delayed *d = arg;
   const struct timespec delay = {0, 2000000};
   nanosleep(&delay, NULL);
   CHECK(d->signal(d->dev, &d->info));
   return NULL;
}

/* --many: wait on 31 pending timelines followed by the GPU's signal.
 * The same readback must already be visible before the queue-idle wait. */
int main(int argc, char **argv)
{
   const int many = argc == 3 && !strcmp(argv[2], "--many");
   if (argc != 2 && !many) return 2;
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
   INSTANCE(vkEnumeratePhysicalDevices) INSTANCE(vkGetPhysicalDeviceMemoryProperties)
   INSTANCE(vkCreateDevice) INSTANCE(vkGetDeviceProcAddr) INSTANCE(vkDestroyInstance)
   uint32_t count = 1;
   VkPhysicalDevice gpu;
   CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
   if (!count) return 1;
   float priority = 1.0f;
   VkDeviceQueueCreateInfo q = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueCount = 1, .pQueuePriorities = &priority };
   VkDeviceCreateInfo d = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &q };
   VkPhysicalDeviceTimelineSemaphoreFeatures tf = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES, .timelineSemaphore = VK_TRUE };
   if (many) d.pNext = &tf;
   VkDevice dev;
   CHECK(vkCreateDevice(gpu, &d, NULL, &dev));
   DEVICE(vkCreateSemaphore) DEVICE(vkDestroySemaphore) DEVICE(vkWaitSemaphores) DEVICE(vkSignalSemaphore)
   DEVICE(vkGetDeviceQueue) DEVICE(vkCreateBuffer) DEVICE(vkGetBufferMemoryRequirements)
   DEVICE(vkAllocateMemory) DEVICE(vkBindBufferMemory) DEVICE(vkMapMemory)
   DEVICE(vkCreateCommandPool) DEVICE(vkAllocateCommandBuffers) DEVICE(vkBeginCommandBuffer)
   DEVICE(vkCmdUpdateBuffer) DEVICE(vkCmdPipelineBarrier) DEVICE(vkEndCommandBuffer)
   DEVICE(vkQueueSubmit) DEVICE(vkQueueWaitIdle) DEVICE(vkResetCommandPool) DEVICE(vkTrimCommandPool)
   DEVICE(vkDestroyCommandPool) DEVICE(vkUnmapMemory) DEVICE(vkDestroyBuffer) DEVICE(vkFreeMemory)
   DEVICE(vkDestroyDevice)
   VkQueue queue;
   vkGetDeviceQueue(dev, 0, 0, &queue);
   VkBufferCreateInfo b = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = sizeof(data) * chunks, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
   VkBuffer buffer;
   CHECK(vkCreateBuffer(dev, &b, NULL, &buffer));
   VkMemoryRequirements req;
   vkGetBufferMemoryRequirements(dev, buffer, &req);
   VkPhysicalDeviceMemoryProperties props;
   vkGetPhysicalDeviceMemoryProperties(gpu, &props);
   uint32_t type = 0, flags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
   for (; type < props.memoryTypeCount; type++)
      if ((req.memoryTypeBits & (1u << type)) && (props.memoryTypes[type].propertyFlags & flags) == flags) break;
   if (type == props.memoryTypeCount) return 1;
   VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = req.size, .memoryTypeIndex = type };
   VkDeviceMemory mem;
   CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
   CHECK(vkBindBufferMemory(dev, buffer, mem, 0));
   void *mapping;
   CHECK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, &mapping));
   VkCommandPoolCreateInfo pci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
   VkCommandPool pool;
   CHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
   VkCommandBufferAllocateInfo cai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = pool, .commandBufferCount = 1 };
   VkCommandBuffer cmd;
   CHECK(vkAllocateCommandBuffers(dev, &cai, &cmd));
   VkCommandBufferBeginInfo begin = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
   VkMemoryBarrier barrier = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
   VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1, .pCommandBuffers = &cmd };
   enum { events = 32 };
   VkSemaphore sem[events];
   uint64_t values[events], ready[frames], missed[frames];
   VkSemaphoreWaitInfo wait = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
      .flags = VK_SEMAPHORE_WAIT_ANY_BIT, .semaphoreCount = events, .pSemaphores = sem, .pValues = values };
   VkTimelineSemaphoreSubmitInfo timeline = { .sType = VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO,
      .signalSemaphoreValueCount = 1, .pSignalSemaphoreValues = &values[events-1] };
   if (many) {
      VkSemaphoreTypeCreateInfo ti = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
         .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE };
      VkSemaphoreCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &ti };
      for (unsigned i = 0; i < events; ++i) {
         CHECK(vkCreateSemaphore(dev, &ci, NULL, &sem[i]));
         values[i] = 1;
      }
      submit.pNext = &timeline;
      submit.signalSemaphoreCount = 1;
      submit.pSignalSemaphores = &sem[events-1];
   }
   uint64_t cpu[frames], total[frames];
   for (unsigned n = 0; n < frames + 8; n++) {
      uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      CHECK(vkBeginCommandBuffer(cmd, &begin));
      for (unsigned i = 0; i < chunks; i++) {
         for (unsigned j = 0; j < words; j++) data[j] = (n + 1) * 1000000u + i * words + j;
         vkCmdUpdateBuffer(cmd, buffer, sizeof(data) * i, sizeof(data), data);
      }
      vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                           0, 1, &barrier, 0, NULL, 0, NULL);
      CHECK(vkEndCommandBuffer(cmd));
      uint64_t recorded = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      if (many) values[events-1] = n + 1;
      CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
      if (many) CHECK(vkWaitSemaphores(dev, &wait, 2000000000ull));
      else CHECK(vkQueueWaitIdle(queue));
      uint64_t done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      for (unsigned j = 0; j < chunks * words; j++) {
         if (((uint32_t *)mapping)[j] != (n + 1) * 1000000u + j) {
            fprintf(stderr, "bad upload %u word %u\n", n, j);
            return 1;
         }
      }
      if (many) {
         CHECK(vkQueueWaitIdle(queue));
         uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         CHECK(vkWaitSemaphores(dev, &wait, 0));
         uint64_t u = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         ++values[events-1];
         if (vkWaitSemaphores(dev, &wait, 0) != VK_TIMEOUT) return 1;
         uint64_t v = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
         if (n >= 8) { ready[n-8] = u-t; missed[n-8] = v-u; }
      }
      CHECK(vkResetCommandPool(dev, pool, 0));
      if (n < 6) vkTrimCommandPool(dev, pool, 0);
      if (n >= 8) { cpu[n-8] = recorded - start; total[n-8] = done - start; }
   }
   qsort(cpu, frames, sizeof(*cpu), compare);
   qsort(total, frames, sizeof(*total), compare);
   if (many) {
      qsort(ready, frames, sizeof(*ready), compare);
      qsort(missed, frames, sizeof(*missed), compare);
      struct delayed signal = {vkSignalSemaphore, dev, {
         .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO, .semaphore = sem[7], .value = 1 }};
      pthread_t thread;
      if (pthread_create(&thread, NULL, signal_later, &signal)) return 1;
      CHECK(vkWaitSemaphores(dev, &wait, UINT64_MAX));
      if (pthread_join(thread, NULL)) return 1;
      wait.flags = 0;
      if (vkWaitSemaphores(dev, &wait, 0) != VK_TIMEOUT) return 1;
      for (unsigned i = 0; i < events; ++i) {
         if (i == 7) continue;
         signal.info.semaphore = sem[i];
         signal.info.value = values[i];
         CHECK(vkSignalSemaphore(dev, &signal.info));
      }
      CHECK(vkWaitSemaphores(dev, &wait, 0));
      for (unsigned i = 0; i < events; ++i) vkDestroySemaphore(dev, sem[i], NULL);
      printf("many: last ready %.3f/%.3f us, none ready %.3f/%.3f us, GPU readback + delayed signal + all ok\n",
             ready[59] / 1e3, ready[118] / 1e3, missed[59] / 1e3, missed[118] / 1e3);
   }
   printf("trim-upload: ok, %d samples, record p50/p99 %.3f/%.3f ms, through %s p50/p99 %.3f/%.3f ms\n",
          frames, cpu[59] / 1e6, cpu[118] / 1e6, many ? "wait-any" : "idle", total[59] / 1e6, total[118] / 1e6);
   vkDestroyCommandPool(dev, pool, NULL);
   vkUnmapMemory(dev, mem);
   vkDestroyBuffer(dev, buffer, NULL);
   vkFreeMemory(dev, mem, NULL);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(instance, NULL);
   return 0;
}
