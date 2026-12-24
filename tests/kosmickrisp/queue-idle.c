/* SPDX-License-Identifier: MIT */
/* Run via queue-idle.sh. Use the driver's submit accounting, completion and
 * wait paths with pthreads and stand-ins for the three GPU status checks. */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "util/u_atomic.h"

struct kk_queue {
   pthread_mutex_t mutex;
   pthread_cond_t cond;
   uint32_t work_in_flight;
};
struct kk_device { struct kk_queue queue; };
struct mtl_feedback_data { void *user_data; };
static struct kk_device device = { { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0 } };
static struct mtl_feedback_data feedback = { &device };
static atomic_uint locks, checks, returned;
static unsigned broadcasts, waiting;
static pthread_cond_t entered = PTHREAD_COND_INITIALIZER;

static void mtx_lock(pthread_mutex_t *mutex)
{
   atomic_fetch_add(&locks, 1);
   assert(pthread_mutex_lock(mutex) == 0);
}
#define mtx_unlock pthread_mutex_unlock

static void cnd_wait(pthread_cond_t *cond, pthread_mutex_t *mutex)
{
   waiting++;
   pthread_cond_signal(&entered);
   assert(pthread_cond_wait(cond, mutex) == 0);
   waiting--;
}

static void cnd_broadcast(pthread_cond_t *cond)
{
   assert(device.queue.work_in_flight == 0);
   broadcasts++;
   pthread_cond_broadcast(cond);
}

#define check_device_lost(dev, data) atomic_fetch_add(&checks, 1)
#define kk_heap_check_demand(dev) atomic_fetch_add(&checks, 1)
#define kk_dgc_icb_check_overflow(dev) atomic_fetch_add(&checks, 1)
#include "queue.inc"

static void *wait_idle(void *data)
{
   kk_queue_wait_for_idle(data);
   atomic_fetch_add(&returned, 1);
   return NULL;
}

static void *complete(void *unused)
{
   for (unsigned i = 0; i < 1024; i++)
      commit_callback(&feedback);
   return NULL;
}

static void exercise_waiters(bool locked_last)
{
   struct kk_queue *queue = &device.queue;
   pthread_t waiters[2], workers[4];
   returned = checks = broadcasts = 0;
   /* Leave one outstanding even after all concurrent callbacks finish. */
   submit(queue);
   for (unsigned i = 0; i < 2; i++)
      assert(!pthread_create(&waiters[i], NULL, wait_idle, queue));
   pthread_mutex_lock(&queue->mutex);
   while (waiting != 2)
      pthread_cond_wait(&entered, &queue->mutex);
   pthread_mutex_unlock(&queue->mutex);

   for (unsigned i = 0; i < 4; i++) {
      for (unsigned j = 0; j < 1024; j++)
         submit(queue);
      assert(!pthread_create(&workers[i], NULL, complete, NULL));
   }
   for (unsigned i = 0; i < 4; i++)
      assert(!pthread_join(workers[i], NULL));
   assert(!returned && !broadcasts && queue->work_in_flight == 1);
   assert(checks == 3 * 4096);
   if (locked_last) {
      /* Present and replay retire their work with this mutex held. */
      pthread_mutex_lock(&queue->mutex);
      kk_queue_work_done_locked(queue);
      pthread_mutex_unlock(&queue->mutex);
   } else {
      commit_callback(&feedback);
   }
   for (unsigned i = 0; i < 2; i++)
      assert(!pthread_join(waiters[i], NULL));
   assert(returned == 2 && broadcasts == 1 && !queue->work_in_flight);
}

int main(int argc, char **argv)
{
   alarm(10); /* Bound a lost wakeup. */
   bool baseline = argc == 2 && !strcmp(argv[1], "--baseline");
   for (unsigned i = 0; i < 64; i++)
      submit(&device.queue);
   unsigned submit_locks = locks;
   for (unsigned i = 0; i < 64; i++)
      commit_callback(&feedback);
   unsigned callback_locks = locks - submit_locks;
   assert(submit_locks == (baseline ? 64 : 0));
   assert(callback_locks == (baseline ? 64 : 1));
   assert(checks == 3 * 64 && broadcasts == 1 && !device.queue.work_in_flight);
   exercise_waiters(false);
   exercise_waiters(true);
   printf("queue-idle: 64 in flight: %u submit locks, %u callback locks; concurrent idle waits OK\n",
          submit_locks, callback_locks);
}
