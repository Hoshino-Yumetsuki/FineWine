/* SPDX-License-Identifier: MIT */
/* See idle-allocator.sh. The server thread may only see a detached reference. */
#include <assert.h>
#include <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct kk_device {
   void *trim_group, *trim_queue;
   uint64_t trim_pending_B;
   bool trim_pressure_only;
   int64_t trim_pressure_ns;
};
struct kk_cmd_buffer { struct kk_device *dev; double drawable_present_duration; };
typedef struct kk_cmd_buffer *VkCommandBuffer;
typedef struct { unsigned mb; bool detached, released; } mtl_command_allocator;
struct stack { size_t size; mtl_command_allocator *items[8]; };
struct kk_cmd_pool {
   struct kk_device *dev;
   struct {
      struct stack free_allocators;
      unsigned idle_allocators;
      int64_t last_sweep_ns;
      bool log_allocators;
   } metal;
};
static int64_t now = 1000000000ll;
static dispatch_semaphore_t gate;
#define VK_FROM_HANDLE(type, name, h) struct type *name = (h)
#define kk_cmd_buffer_device(c) ((c)->dev)
#define kk_cmd_pool_device(p) ((p)->dev)
#define os_time_get_nano() now
#define unlikely(x) (x)
#define MIN2(a,b) ((a)<(b)?(a):(b))
#define MAX2(a,b) ((a)>(b)?(a):(b))
#define p_atomic_add(p,v) __atomic_add_fetch(p,v,__ATOMIC_ACQ_REL)
#define p_atomic_read(p) __atomic_load_n(p, __ATOMIC_ACQUIRE)
#define p_atomic_set(p,v) __atomic_store_n(p, v, __ATOMIC_RELEASE)
#define p_atomic_cmpxchg(p,o,n) __sync_val_compare_and_swap(p,o,n)
#define _mesa_hash_table_remove_key(table, a) detach(a)
#define _mesa_hash_table_insert(...) assert(0)
#define mtl_new_command_allocator(h) ((void)dev, (mtl_command_allocator *)NULL)
#define util_dynarray_num_elements(a,t) ((a)->size / sizeof(t))
#define util_dynarray_pop(a,t) ((a)->items[((a)->size -= sizeof(t))/sizeof(t)])
#define util_dynarray_begin(a) ((a)->items)
#define mtl_command_allocator_allocated_size(a) ((uint64_t)(a)->mb << 20)
#define kk_cmd_pool_allocator_age_ns(p,a,t) 0
#define kk_cmd_pool_allocator_expired(p,b,age) ((void)(age), (b) > (64ull << 20))
#define kk_cmd_pool_sweep_uploads(p) ((void)0)
#define kk_cmd_pool_log_release(...) ((void)0)
#define mesa_logi(...) ((void)0)
static void detach(mtl_command_allocator *a)
{
   assert(!a->detached);
   a->detached = true;
}
static void mtl_release(void *ptr)
{
   mtl_command_allocator *a = ptr;
   assert(!dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
   assert(a->detached && !a->released);
   a->released = true;
}
static void kk_cmd_pool_release_allocator(struct kk_cmd_pool *pool, mtl_command_allocator *a)
{
   detach(a);
   a->released = true;
}
#include "trim.inc"

static void tick(struct kk_cmd_pool *p, struct kk_cmd_buffer *cmd, bool paging)
{
   now += 1000000000ll;
   kk_set_drawable_present_duration(cmd, .04, paging);
   assert(cmd->drawable_present_duration == .04);
   kk_cmd_pool_sweep_allocators(p, now);
}
static void drain(struct kk_device *dev, unsigned count)
{
   for (unsigned i = 0; i < count; i++) dispatch_semaphore_signal(gate);
   assert(!dispatch_group_wait((dispatch_group_t)dev->trim_group,
                               dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
   assert(p_atomic_read(&dev->trim_pending_B) == 0);
}

struct submissions {
   struct kk_device *dev;
   mtl_command_allocator allocators[64];
};
static void submit(void *data, size_t i)
{
   struct submissions *batch = data;
   struct kk_cmd_pool local = {.dev = batch->dev};
   mtl_command_allocator *a = &batch->allocators[i];
   bool ok = kk_cmd_pool_defer_release(&local, a, now, 1ull << 20, true);
   assert(ok == a->detached);
}

int main(void)
{
   gate = dispatch_semaphore_create(0);
   dispatch_group_t group = dispatch_group_create();
   dispatch_queue_t queue = dispatch_queue_create("test.trim", DISPATCH_QUEUE_SERIAL);
   struct kk_device dev = {.trim_group = group, .trim_queue = queue, .trim_pressure_only = true};
   struct kk_cmd_buffer cmd = {&dev};
   struct kk_cmd_pool p = {.dev = &dev};
   mtl_command_allocator a[] = {{12}, {32}, {16}, {40}, {56}};
   struct stack *s = &p.metal.free_allocators;
   for (unsigned i = 0; i < 5; ++i) s->items[i] = a+i;
   s->size = 5 * sizeof(*s->items);
   tick(&p, &cmd, false);
   tick(&p, &cmd, false);
   assert(p.metal.idle_allocators == 5);
   assert(kk_cmd_pool_get_allocator(&p) == a+4);
   s->size += sizeof(*s->items); /* return it; it is hot, not a victim */
   tick(&p, &cmd, true);
   assert(a[1].detached && !a[4].detached && !a[3].detached);
   assert(s->items[1] == a+2 && p.metal.idle_allocators == 4);
   tick(&p, &cmd, true); /* a blocked worker must not delay recording */
   assert(p.metal.idle_allocators == 4);
   assert(p_atomic_read(&dev.trim_pending_B) == (32ull << 20));
   drain(&dev, 1);
   assert(a[1].released);
   now += 3000000000ll;
   tick(&p, &cmd, false); /* pressure is stale */
   assert(p.metal.idle_allocators == 4);
   assert(!kk_cmd_pool_defer_release(&p, a, now, 96ull << 20, true));
   a[0].mb = 96;
   tick(&p, &cmd, true); /* normal expiration wins over discretionary trim */
   assert(a[0].detached && p.metal.idle_allocators == 3);
   assert(!kk_cmd_pool_defer_release(&p, a+2, now, 16ull << 20, false));
   assert(p_atomic_read(&dev.trim_pending_B) == (96ull << 20));
   memset(&p, 0xa5, sizeof(p)); /* poison pool before allowing release */
   drain(&dev, 1);
   assert(a[0].released && !a[2].detached && !a[3].detached && !a[4].detached);

   p = (struct kk_cmd_pool){.dev = &dev};
   mtl_command_allocator large[] = {{96}, {80}, {80}, {80}, {257}};
   for (unsigned i = 0; i < 5; i++) s->items[i] = large+i;
   s->size = 5 * sizeof(*s->items);
   tick(&p, &cmd, true);
   assert(!s->size && p_atomic_read(&dev.trim_pending_B) == (256ull << 20));
   assert(large[3].released && large[4].released); /* budget and oversized fallbacks */
   memset(&p, 0xa5, sizeof(p));
   drain(&dev, 3);
   for (unsigned i = 0; i < 5; i++) assert(large[i].detached && large[i].released);

   /* Race independent pools against an intentionally stalled consumer. */
   struct submissions batch = {.dev = &dev};
   dispatch_apply_f(64, DISPATCH_APPLY_AUTO, &batch, submit);
   assert(p_atomic_read(&dev.trim_pending_B) == (256ull << 20));
   unsigned admitted = 0;
   for (unsigned i = 0; i < 64; i++) admitted += batch.allocators[i].detached;
   assert(admitted == 32);
   drain(&dev, admitted);
   for (unsigned i = 0; i < 64; i++)
      assert(batch.allocators[i].detached == batch.allocators[i].released);
   dispatch_release(group);
   dispatch_release(queue);
   dispatch_release(gate);
   puts("idle-allocator: hot stack, spare, stale pressure, expiry, 256 MiB/32 jobs, teardown: ok");
}
