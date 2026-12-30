/* Stress the admission loop with seven producers and a full background pool.
 * Only the condition waits, waiter list and enqueue loop are real. The test
 * controls slot release, shader state and budget eligibility under the lock.
 */
#undef NDEBUG
#include "util/list.h"
#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#define KK_COMPILE_AHEAD 32
#define mesa_logi(...) ((void)0)
#define mtx_lock pthread_mutex_lock
#define mtx_unlock pthread_mutex_unlock
#define cnd_broadcast pthread_cond_broadcast
struct kk_device {
   bool foreground;
   int compile_source;
};
struct kk_shader {
   bool compile_queued, compile_running, compile_done;
   int compile_item;
};
static struct {
   pthread_mutex_t mtx;
   pthread_cond_t done;
   struct list_head background_waiters;
   int thread_count, sched, pending;
   bool throttled;
} kk_pool = {.mtx = PTHREAD_MUTEX_INITIALIZER,
             .done = PTHREAD_COND_INITIALIZER,
             .thread_count = 4,
             .pending = 32};
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int waits[8], order[1000], n, blocked = -1;
static _Thread_local int id;
static struct kk_device dev[8];
static struct kk_shader sh[8];
static bool hold_originals = true;
static bool needs_frame[8];
static int cnd_wait(pthread_cond_t *c, pthread_mutex_t *m)
{
   waits[id]++;
   pthread_cond_broadcast(&changed);
   do {
      assert(!pthread_cond_wait(c, m));
   } while (hold_originals && id < 7);
   return 0;
}
#define kk_program_msl_bytes(s) 1
#define kk_compile_cost(b) (b)
#define kk_task_urgent(x) needs_frame[id]
#define kk_compile_background(d) (!(d)->foreground)
#define kk_compile_background_pending_locked() kk_pool.pending
#define kk_compile_admit_locked(c, u) (id != blocked)
#define os_time_get_nano() 0
#define kk_compile_sched_queue(...) true
#define kk_compile_sched_urgent(...) true
static void kk_compile_queued_locked(struct kk_device *d, struct kk_shader *s, uint64_t cost)
{
   if (!d->foreground)
      assert(++kk_pool.pending <= 32);
   order[n++] = id;
   s->compile_queued = true;
   pthread_cond_broadcast(&changed);
}
#include "enqueue.inc"

static pthread_t t[8];
static void *producer(void *p)
{
   id = (int)(intptr_t)p;
   kk_compile_enqueue(&dev[id], &sh[id]);
   return NULL;
}
static void add(int i)
{
   mtx_lock(&kk_pool.mtx);
   waits[i] = 0;
   sh[i] = (struct kk_shader){0};
   assert(!pthread_create(&t[i], NULL, producer, (void *)(intptr_t)i));
   while (!waits[i] && !sh[i].compile_queued)
      pthread_cond_wait(&changed, &kk_pool.mtx);
   mtx_unlock(&kk_pool.mtx);
}
static void finish(int i) { assert(!pthread_join(t[i], NULL)); }
static void release(int slots)
{
   mtx_lock(&kk_pool.mtx);
   int target = n + slots;
   kk_pool.pending -= slots;
   cnd_broadcast(&kk_pool.done);
   while (n < target)
      pthread_cond_wait(&changed, &kk_pool.mtx);
   mtx_unlock(&kk_pool.mtx);
}
int main(void)
{
   alarm(30);
   list_inithead(&kk_pool.background_waiters);
   for (int i = 0; i < 7; i++)
      add(i);
   /* New producer arrives after completion but before the woken workers
    * regain the mutex. Delay wakeups to force the same interleaving. */
   mtx_lock(&kk_pool.mtx);
   kk_pool.pending--;
   mtx_unlock(&kk_pool.mtx);
   add(7);
   mtx_lock(&kk_pool.mtx);
   assert(n == 0);
   hold_originals = false;
   mtx_unlock(&kk_pool.mtx);
   mtx_lock(&kk_pool.mtx);
   cnd_broadcast(&kk_pool.done);
   while (n < 1)
      pthread_cond_wait(&changed, &kk_pool.mtx);
   mtx_unlock(&kk_pool.mtx);
   finish(0);
   assert(order[0] == 0);
   release(7);
   for (int i = 1; i < 8; i++) {
      finish(i);
      assert(order[i] == i);
   }
   for (int round = 0; round < 100; round++) {
      n = 0;
      for (int i = 0; i < 7; i++)
         add(i);
      release(7);
      for (int i = 0; i < 7; i++) {
         finish(i);
         assert(order[i] == i);
      }
   }
   /* Urgent work still respects the cap but bypasses normal waiters. */
   n = 0;
   hold_originals = true;
   add(0);
   needs_frame[7] = true;
   add(7);
   mtx_lock(&kk_pool.mtx);
   assert(n == 0);
   mtx_unlock(&kk_pool.mtx);
   release(1);
   finish(7);
   assert(order[0] == 7);
   needs_frame[7] = false;
   mtx_lock(&kk_pool.mtx);
   hold_originals = false;
   mtx_unlock(&kk_pool.mtx);
   release(1);
   finish(0);
   /* Head loses its budget, next shader finishes elsewhere, third must run. */
   n = 0;
   add(0);
   add(1);
   add(2);
   mtx_lock(&kk_pool.mtx);
   blocked = 0;
   sh[1].compile_done = true;
   mtx_unlock(&kk_pool.mtx);
   release(1);
   finish(1);
   finish(2);
   assert(order[0] == 2);
   /* A submitted device must not wait behind the full replay pool. */
   dev[7].foreground = true;
   add(7);
   finish(7);
   assert(order[1] == 7);
   mtx_lock(&kk_pool.mtx);
   blocked = -1;
   mtx_unlock(&kk_pool.mtx);
   release(1);
   finish(0);
   assert(order[2] == 0);
   add(0);
   add(1);
   mtx_lock(&kk_pool.mtx);
   kk_pool.thread_count = 0;
   cnd_broadcast(&kk_pool.done);
   mtx_unlock(&kk_pool.mtx);
   finish(0);
   finish(1);
   assert(list_is_empty(&kk_pool.background_waiters));
   puts("FIFO, budget, cancellation, foreground and shutdown passed");
   return 0;
}
