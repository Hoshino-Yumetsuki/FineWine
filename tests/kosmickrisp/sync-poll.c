/* SPDX-License-Identifier: MIT */
/* Run with sync-poll.sh. Compile as C for deterministic deadline checks,
 * Objective-C for the Metal GPU check and comparison against pre-0069. */
#include "mtl_sync.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

struct vk_device { volatile bool lost; };
struct vk_sync { unsigned unused; };
struct kk_sync_timeline { struct vk_sync base; mtl_shared_event *mtl_handle; };
typedef enum { VK_SUCCESS, VK_TIMEOUT = 2, VK_ERROR_DEVICE_LOST = -4 } VkResult;
enum vk_sync_wait_flags { VK_SYNC_WAIT_COMPLETE, VK_SYNC_WAIT_PENDING };
#define vk_device_is_lost(d) ((d)->lost)
#define container_of(p,t,m) ((t *)((char *)(p) - offsetof(t,m)))
#define OS_TIMEOUT_INFINITE UINT64_MAX
#define MIN2(a,b) ((a) < (b) ? (a) : (b))

#ifndef __OBJC__
static const uint64_t now = 12345, target = (UINT64_C(1) << 40) + 1;
static struct {
   uint64_t value, ms[3], wake_ns;
   unsigned clocks, reads, waits, succeed_on;
} event;

static int64_t
os_time_get_nano(void)
{
   event.clocks++;
   return event.waits && event.wake_ns ? event.wake_ns : now;
}

uint64_t
mtl_shared_event_get_signaled_value(mtl_shared_event *handle)
{
   assert(handle == &event);
   event.reads++;
   return event.value;
}

int
mtl_shared_event_wait_until_signaled_value(mtl_shared_event *handle,
                                           uint64_t value, uint64_t ms)
{
   assert(handle == &event && value == target && event.waits < 3);
   event.ms[event.waits++] = ms;
   return event.waits == event.succeed_on;
}

#include "after.inc"

static VkResult
check_wait(uint64_t deadline, bool lost, uint64_t value, unsigned succeed_on)
{
   struct vk_device device = { .lost = lost };
   struct kk_sync_timeline sync = { .mtl_handle = &event };
   event = (__typeof__(event)){ .value = value, .succeed_on = succeed_on };
   return kk_timeline_wait(&device, &sync.base, target, VK_SYNC_WAIT_COMPLETE, deadline);
}

int
main(void)
{
   assert(check_wait(now, false, target - 1, 0) == VK_TIMEOUT);
   assert(event.clocks == 1 && event.reads == 1 && !event.waits);
   assert(check_wait(now - 1, true, target - 1, 0) == VK_ERROR_DEVICE_LOST);
   assert(event.reads == 1 && !event.waits);

   /* Even an equal or greater value cannot manufacture a successful wait. */
   assert(check_wait(now, false, target, 1) == VK_SUCCESS);
   assert(event.waits == 1 && event.ms[0] == 0);
   assert(check_wait(now - 1, false, target + 1, 0) == VK_TIMEOUT);
   assert(event.waits == 1 && event.ms[0] == 0);

   /* Mesa passes literal zero during wait-any. */
   assert(check_wait(0, false, 0, 0) == VK_TIMEOUT);
   assert(!event.clocks && !event.reads && event.waits == 1 && !event.ms[0]);
   assert(check_wait(0, false, target, 1) == VK_SUCCESS);
   assert(!event.clocks && !event.reads && event.waits == 1 && !event.ms[0]);

   assert(check_wait(now + 1, false, 0, 0) == VK_TIMEOUT);
   assert(!event.reads && event.waits == 1 && event.ms[0] == 1);
   assert(check_wait(now + 100000000, false, 0, 0) == VK_TIMEOUT);
   assert(event.waits == 1 && event.ms[0] == 100);
   assert(check_wait(now + 200000001, false, 0, 3) == VK_SUCCESS);
   assert(event.waits == 3 && event.ms[0] == 100 && event.ms[1] == 100 && event.ms[2] == 1);
   assert(check_wait(OS_TIMEOUT_INFINITE, false, 0, 2) == VK_SUCCESS);
   assert(!event.clocks && !event.reads && event.waits == 2 && event.ms[1] == 100);
   assert(check_wait(OS_TIMEOUT_INFINITE, true, 0, 0) == VK_ERROR_DEVICE_LOST);
   assert(event.waits == 1 && event.ms[0] == 100);
   /* The first 100 ms wait woke late. Do not add a second 100 ms wait
    * after the deadline or round an outstanding fraction down to zero. */
   struct vk_device dev = {0};
   struct kk_sync_timeline sync = { .mtl_handle = &event };
   event = (__typeof__(event)){ .wake_ns = now + 350000000 };
   assert(kk_timeline_wait(&dev, &sync.base, target, 0, now + 250000000) == VK_TIMEOUT);
   assert(event.waits == 1 && event.ms[0] == 100);
   event = (__typeof__(event)){ .wake_ns = now + 240999999 };
   assert(kk_timeline_wait(&dev, &sync.base, target, 0, now + 250000000) == VK_TIMEOUT);
   assert(event.waits == 2 && event.ms[1] == 10);
   puts("sync-poll: deadline and late wakeup checks passed");
}
#else
#import <Metal/Metal.h>

/* Mesa's timespec_get(TIME_MONOTONIC) uses clock_gettime on macOS. */
static int64_t __attribute__((noinline))
os_time_get_nano(void)
{
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return ts.tv_nsec + ts.tv_sec * INT64_C(1000000000);
}

#define kk_timeline_wait wait_before
#include "before.inc"
#undef kk_timeline_wait
#include "after.inc"

static double
measure(__typeof__(kk_timeline_wait) *wait, struct vk_sync *sync, uint64_t deadline,
        uint64_t value, unsigned count)
{
   struct vk_device device = {0};
   VkResult expected = value == 1 ? VK_SUCCESS : VK_TIMEOUT;
   uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
   for (unsigned i = 0; i < count; i++)
      assert(wait(&device, sync, value, VK_SYNC_WAIT_COMPLETE, deadline) == expected);
   return (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / count;
}

static int
compare(const void *a, const void *b)
{
   double x = *(const double *)a, y = *(const double *)b;
   return (x > y) - (x < y);
}

static void
bench(struct vk_sync *sync, uint64_t deadline, uint64_t value)
{
   enum { batches = 11 };
   const unsigned count = value == 1 ? 100000 : 1000;
   double samples[2][batches];
   for (int i = -1; i < batches; i++) { /* warm up, then alternate order */
      for (int j = 0; j < 2; j++) {
         int after = (i + 1 + j) % 2;
         double ns = measure(after ? kk_timeline_wait : wait_before, sync,
                             deadline, value, count);
         if (i >= 0)
            samples[after][i] = ns;
      }
   }
   for (int i = 0; i < 2; i++)
      qsort(samples[i], batches, sizeof(double), compare);
   printf("%s, %s: median ns/wait (%d x %u) before %.2f after %.2f\n",
          deadline ? "expired" : "literal zero", value == 1 ? "ready" : "pending",
          batches, count, samples[0][batches / 2], samples[1][batches / 2]);
}

int
main(void)
{
   @autoreleasepool {
      id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
      if (!gpu) {
         fputs("sync-poll: no Metal device\n", stderr);
         return 77;
      }
      id<MTLSharedEvent> signal = [gpu newSharedEvent];
      id<MTLBuffer> buf = [gpu newBufferWithLength:256 options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> queue = [gpu newCommandQueue];
      assert(signal && buf && queue);
      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
      [blit fillBuffer:buf range:NSMakeRange(0, 256) value:0x5a];
      [blit endEncoding];
      [cmd encodeSignalEvent:signal value:1];
      [cmd commit];

      struct vk_device device = {0};
      struct kk_sync_timeline sync = { .mtl_handle = signal };
      int64_t until = os_time_get_nano() + INT64_C(5000000000);
      while (kk_timeline_wait(&device, &sync.base, 1, VK_SYNC_WAIT_COMPLETE, 1) == VK_TIMEOUT)
         assert(os_time_get_nano() < until);
      for (unsigned i = 0; i < 256; i++)
         assert(((uint8_t *)buf.contents)[i] == 0x5a);
      printf("sync-poll: %s GPU write visible after wait\n", gpu.name.UTF8String);
      for (uint64_t deadline = 0; deadline <= 1; deadline++) {
         bench(&sync.base, deadline, 1);
         bench(&sync.base, deadline, 2);
      }
      [buf release];
      [queue release];
      [signal release];
      [gpu release];
   }
}
#endif
