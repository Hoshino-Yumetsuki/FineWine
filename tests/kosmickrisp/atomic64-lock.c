/* SPDX-License-Identifier: MIT */
/* CPU-only. With MESA pointing at the patched source, run from the repo root:
 *   work=$(mktemp -d)
 *   awk '/^kk_device_lock_atomic64\(/ {print prev; copy=1} copy {print; if (/^}/) exit} {prev=$0}' \
 *     "$MESA/src/kosmickrisp/vulkan/kk_device.c" > "$work/atomic64.inc"
 *   cc -std=c11 -pthread -DUSE_GCC_ATOMIC_BUILTINS -I"$work" -I"$MESA/src" -I"$MESA/include" \
 *     tests/kosmickrisp/atomic64-lock.c -o "$work/test" && "$work/test"
 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include "util/bitscan.h"
#include "util/u_atomic.h"

static struct kk_bo { void *cpu; } bo;
static struct kk_device {
   bool has_queue;
   struct { unsigned waits; } queue;
   struct {
      struct kk_bo *bo;
      pthread_mutex_t lock;
      uint32_t locked;
   } atomic64;
} dev = {.has_queue = true, .atomic64 = {.bo = &bo, .lock = PTHREAD_MUTEX_INITIALIZER}};

static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static unsigned attempts;

/* The first caller drops the mutex until the second has also missed the
 * fast check. Both then run the real critical section under the same mutex. */
static void
simple_mtx_lock(pthread_mutex_t *lock)
{
   pthread_mutex_lock(lock);
   if (++attempts == 2)
      pthread_cond_signal(&ready);
   while (attempts < 2)
      pthread_cond_wait(&ready, lock);
}

#define simple_mtx_unlock pthread_mutex_unlock
#define kk_queue_wait_for_idle(q) ((q)->waits++)
#include "atomic64.inc"

enum { BUFFER = 1u << 0, IMAGE = 1u << 1 };

static void *
request_buffer(void *arg)
{
   kk_device_lock_atomic64(arg, BUFFER);
   return NULL;
}

static void
check(bool ok, const char *what)
{
   if (!ok) {
      fprintf(stderr, "atomic64-lock: %s\n", what);
      exit(1);
   }
}

int
main(void)
{
   uint32_t flags[2] = {0};
   bo.cpu = flags;
   pthread_t worker;
   check(!pthread_create(&worker, NULL, request_buffer, &dev), "create worker");
   request_buffer(&dev);
   check(!pthread_join(worker, NULL), "join worker");
   check(attempts == 2 && dev.queue.waits == 1, "expected one queue wait for two misses");
   check(dev.atomic64.locked == BUFFER && flags[0] == 1 && !flags[1], "buffer flags");

   kk_device_lock_atomic64(&dev, BUFFER | IMAGE);
   check(dev.queue.waits == 2 && dev.atomic64.locked == (BUFFER | IMAGE) &&
         flags[0] == 1 && flags[1] == 1, "new image class needs one more wait");
   kk_device_lock_atomic64(&dev, IMAGE);
   kk_device_lock_atomic64(&dev, 0);
   check(attempts == 3 && dev.queue.waits == 2, "fast path took the mutex");

   dev.has_queue = false;
   dev.atomic64.locked = BUFFER;
   flags[1] = 0;
   kk_device_lock_atomic64(&dev, IMAGE);
   check(dev.queue.waits == 2 && dev.atomic64.locked == (BUFFER | IMAGE) &&
         flags[1] == 1, "queue-less transition must preserve the buffer class");
   puts("atomic64-lock: ok");
   return 0;
}
