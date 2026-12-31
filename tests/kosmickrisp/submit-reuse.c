/* SPDX-License-Identifier: MIT */
/* Run run-submit-reuse.sh against a patched Mesa source tree. The list and
 * device code is extracted, only Metal and BO creation/destruction are fake. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "util/list.h"
#include "util/u_atomic.h"

typedef void mtl_buffer, mtl_heap;
struct set { unsigned updates, committed, commits, requests; };
struct kk_device {
   struct { pthread_mutex_t mutex; struct set *handle; bool dirty; } residency_set;
   uint32_t extra_upload_bos;
};
#define simple_mtx_lock pthread_mutex_lock
#define simple_mtx_unlock pthread_mutex_unlock
#define mtl_residency_set_add_allocation(s, p) ((s)->updates++)
#define mtl_residency_set_remove_allocation(s, p) ((s)->updates++)
static void mtl_residency_set_commit(struct set *s)
{
   s->commits++;
   s->committed = s->updates;
}
static void mtl_residency_set_request_residency(struct set *s)
{
   assert(s->commits == ++s->requests);
}

struct kk_cmd_bo { void *bo; struct list_head link; };
struct kk_cmd_pool {
   struct list_head free_bos;
   unsigned num_free_bos, idle_bos;
   struct kk_device *device;
};
#define kk_cmd_pool_device(pool) ((pool)->device)
typedef int VkResult;
#define VK_SUCCESS 0
static _Atomic unsigned created, destroyed;
static int kk_cmd_bo_create(struct kk_cmd_pool *pool, struct kk_cmd_bo **out)
{
   *out = calloc(1, sizeof(**out));
   assert(*out);
   created++;
   return VK_SUCCESS;
}
static void kk_cmd_bo_destroy(struct kk_cmd_pool *pool, struct kk_cmd_bo *bo)
{
   destroyed++;
   free(bo);
}
#include "submit.inc"

static void frame(struct kk_cmd_pool *pool, unsigned count)
{
   struct list_head bos;
   list_inithead(&bos);
   for (unsigned i = 0; i < count; i++) {
      struct kk_cmd_bo *bo;
      assert(kk_cmd_pool_alloc_bo(pool, &bo) == VK_SUCCESS);
      list_addtail(&bo->link, &bos);
   }
   kk_cmd_pool_free_bo_list(pool, &bos);
   assert(list_is_empty(&bos));
}

/* After a burst, a small frame should always reuse the hot subset. Count
 * actual backing objects touched, not the reserved capacity of the pool. */
static unsigned post_burst(struct kk_cmd_pool *pool)
{
   struct kk_cmd_bo *seen[KK_CMD_POOL_BO_MAX];
   unsigned count = 0;
   frame(pool, KK_CMD_POOL_BO_MAX);
   for (unsigned n = 0; n < 120; ++n) {
      struct list_head bos;
      list_inithead(&bos);
      for (unsigned i = 0; i < 4; ++i) {
         struct kk_cmd_bo *bo;
         assert(kk_cmd_pool_alloc_bo(pool, &bo) == VK_SUCCESS);
         unsigned j = 0;
         while (j < count && seen[j] != bo) ++j;
         if (j == count) {
            assert(count < KK_CMD_POOL_BO_MAX);
            seen[count++] = bo;
         }
         list_addtail(&bo->link, &bos);
      }
      kk_cmd_pool_free_bo_list(pool, &bos);
   }
   kk_cmd_pool_destroy_bos(pool);
   return count;
}

static void *burst(void *arg)
{
   frame(arg, KK_CMD_POOL_BO_MAX + 1);
   return NULL;
}

static void competing_pools(void)
{
   struct kk_device dev = {0};
   struct kk_cmd_pool pools[4] = {0};
   pthread_t workers[4];
   for (unsigned i = 0; i < 4; ++i) {
      pools[i].device = &dev;
      list_inithead(&pools[i].free_bos);
      assert(!pthread_create(&workers[i], NULL, burst, &pools[i]));
   }
   unsigned retained = 0;
   for (unsigned i = 0; i < 4; ++i) {
      assert(!pthread_join(workers[i], NULL));
      assert(pools[i].num_free_bos >= KK_CMD_POOL_BO_BASE);
      assert(pools[i].num_free_bos <= KK_CMD_POOL_BO_MAX);
      retained += pools[i].num_free_bos;
   }
   assert(retained == 4 * KK_CMD_POOL_BO_BASE + KK_DEVICE_BO_EXTRA);
   assert(dev.extra_upload_bos == KK_DEVICE_BO_EXTRA);

   /* Ordinary reuse, a cold sweep and trim must each return their charges. */
   for (unsigned i = 0; i < 4; ++i) {
      unsigned before = created;
      frame(&pools[i], pools[i].num_free_bos);
      assert(created == before);
      kk_cmd_pool_sweep_uploads(&pools[i]);
      frame(&pools[i], 4);
      kk_cmd_pool_sweep_uploads(&pools[i]);
   }
   unsigned extra = 0;
   for (unsigned i = 0; i < 4; ++i)
      if (pools[i].num_free_bos > KK_CMD_POOL_BO_BASE)
         extra += pools[i].num_free_bos - KK_CMD_POOL_BO_BASE;
   assert(extra < KK_DEVICE_BO_EXTRA && dev.extra_upload_bos == extra);
   for (unsigned i = 0; i < 4; ++i)
      kk_cmd_pool_destroy_bos(&pools[i]);
   assert(!dev.extra_upload_bos && created == destroyed);
   printf("competing pools: %u retained, %u surplus after sweep, all released\n",
          retained, extra);
}

static void *submit(void *p)
{
   for (int i = 0; i < 1024; i++)
      kk_device_make_resources_resident(p);
   return NULL;
}

int main(void)
{
   competing_pools();
   struct kk_device uploads = {0};
   struct kk_cmd_pool pool = { .device = &uploads };
   list_inithead(&pool.free_bos);
   for (int i = 0; i < 3; i++) {
      frame(&pool, KK_CMD_POOL_BO_MAX);
      kk_cmd_pool_destroy_bos(&pool);
   }
   unsigned before = created;
   for (int i = 0; i < 120; i++)
      frame(&pool, 8);
   unsigned fresh = created - before;
   frame(&pool, KK_CMD_POOL_BO_MAX + 2);
   unsigned retained = created - destroyed;
   unsigned warm = created;
   for (unsigned i = 0; i < 20; ++i)
      frame(&pool, KK_CMD_POOL_BO_MAX);
   assert(created == warm);
   kk_cmd_pool_destroy_bos(&pool);
   assert(!uploads.extra_upload_bos && created == destroyed);

   struct set set = {0};
   struct kk_device dev = { .residency_set = {PTHREAD_MUTEX_INITIALIZER, &set, true} };
   kk_device_add_heap_to_residency_set(&dev, NULL);
   kk_device_add_buffer_to_residency_set(&dev, NULL);
   pthread_t worker;
   assert(!pthread_create(&worker, NULL, submit, &dev));
   submit(&dev);
   assert(!pthread_join(worker, NULL));
   assert(set.committed == 2);
   kk_device_remove_buffer_from_residency_set(&dev, NULL);
   kk_device_make_resources_resident(&dev);
   assert(set.committed == 3);
   kk_device_remove_heap_from_residency_set(&dev, NULL);
   kk_device_make_resources_resident(&dev);
   assert(set.committed == 4);
   kk_device_add_buffer_to_residency_set(&dev, NULL);
   kk_device_make_resources_resident(&dev);
   assert(set.committed == 5);
   kk_device_add_heap_to_residency_set(&dev, NULL);
   kk_device_make_resources_resident(&dev);
   assert(set.committed == 6);
   printf("submit-reuse: after trim %u new BOs/120 frames, %u retained after overflow, %u commits/2052 submits\n",
          fresh, retained, set.commits);
   frame(&pool, 32);
   kk_cmd_pool_sweep_uploads(&pool);
   assert(pool.num_free_bos == 32 && pool.idle_bos == 32);
   unsigned stamp = created;
   for (unsigned n = 0; n < 16; ++n) {
      frame(&pool, 4);
      kk_cmd_pool_sweep_uploads(&pool);
      assert(pool.num_free_bos == (n < 12 ? 30 - 2 * n : 8));
   }
   assert(created == stamp);
   printf("idle sweep: 32 -> %u BOs; %u recreated\n", pool.num_free_bos, created - stamp);
   frame(&pool, 32);
   kk_cmd_pool_sweep_uploads(&pool);
   assert(pool.num_free_bos == 32);
   kk_cmd_pool_destroy_bos(&pool);
   kk_cmd_pool_sweep_uploads(&pool);
   assert(!pool.idle_bos);
   unsigned touched = post_burst(&pool);
   printf("post-burst: %u distinct BOs over 120 four-BO frames\n", touched);
   return fresh != 8 || retained != KK_CMD_POOL_BO_MAX || pool.num_free_bos || set.commits != 5 ||
          touched != 4 || created != destroyed;
}
