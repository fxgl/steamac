/* KosmicKrisp's helper threads (src/kosmickrisp/vulkan/kk_task.c), without Vulkan: what a frame needs is not held up by
 * what nobody needs.
 *   - with every thread that ordinary tasks may use busy, a raised task still starts at once, and before older ones;
 *   - a task raised while it runs is urgent from then on, and what it asks about itself says so (kk_task_urgent): the
 *     compile it queues last keeps the urgency;
 *   - outside of tasks the caller's own answer holds;
 *   - finish runs a queued task on the calling thread; release after the run frees; drain drops queued tasks;
 *   - drain leaves a queued task that a running one waits for: a game closed while its pipelines were created took
 *     the VM down (STEAMAC-10Z).
 * Runs in the steamac Meson suite with kk_task.c. */
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "kk_task.h"

static int failures;
#define CHECK(cond, ...) \
   do { if (!(cond)) { failures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static atomic_bool hold;
static atomic_int running, order;

struct job {
   struct kk_task task;
   bool blocks;
   atomic_int position;
   atomic_bool urgent_at_start, urgent_at_end;
};

static void
nap(void)
{
   nanosleep(&(struct timespec){.tv_nsec = 200000}, NULL);
}

static void
job_run(void *data)
{
   struct job *j = data;
   j->urgent_at_start = kk_task_urgent(false);
   j->position = ++order;
   running++;
   while (j->blocks && hold)
      nap();
   j->urgent_at_end = kk_task_urgent(false);
   running--;
}

static bool
wait_for(atomic_int *value, int wanted)
{
   for (int i = 0; i < 10000 && *value != wanted; i++)
      nap();
   return *value == wanted;
}

static int released;

static void
job_release(void *data)
{
   (void)data;
   released++;
}

/* A pipeline whose fragment shader another task translates */
static struct job inner;
static atomic_bool outer_go, inner_queued;

static void
outer_run(void *data)
{
   running++;
   while (!outer_go)
      nap();
   kk_task_start(&inner.task, job_run, &inner, data, false);
   inner_queued = true;
   nanosleep(&(struct timespec){.tv_nsec = 100000000}, NULL); /* The drain comes */
   kk_task_finish(&inner.task);
   running--;
}

int
main(void)
{
   static struct job ordinary[64], late;
   const int device = 0;

   CHECK(kk_task_urgent(true) && !kk_task_urgent(false), "outside of tasks");

   /* Every ordinary task blocks: some run, the rest is queued */
   hold = true;
   for (int i = 0; i < 64; i++) {
      ordinary[i].blocks = true;
      kk_task_start(&ordinary[i].task, job_run, &ordinary[i], &device, false);
   }
   nanosleep(&(struct timespec){.tv_nsec = 100000000}, NULL);
   const int busy = running;
   CHECK(busy >= 1 && busy < 64, "%d ordinary tasks run", busy);
   const long cpus = sysconf(_SC_NPROCESSORS_ONLN);
   const long threads = cpus / 2 < 2 ? 2 : cpus / 2 > 8 ? 8 : cpus / 2;
   CHECK(busy == threads - 1, "%d ordinary tasks run on %ld threads", busy, threads);

   /* The last one is raised: it does not wait for any of them */
   ordinary[63].blocks = false;
   kk_task_raise(&ordinary[63].task);
   CHECK(wait_for(&ordinary[63].position, busy + 1), "a raised task waits behind ordinary ones");
   CHECK(ordinary[63].urgent_at_start, "a raised task does not know it is urgent");
   /* So does one that starts urgent */
   kk_task_start(&late.task, job_run, &late, &device, true);
   CHECK(wait_for(&late.position, busy + 2), "an urgent task waits behind ordinary ones");

   /* Raised while it runs */
   kk_task_raise(&ordinary[0].task);
   kk_task_finish(&late.task);

   /* This thread runs a queued one itself */
   ordinary[62].blocks = false;
   kk_task_finish(&ordinary[62].task);
   CHECK(ordinary[62].position == busy + 3 && !ordinary[62].urgent_at_end, "finish did not run the task here");

   kk_task_release(&ordinary[62].task, job_release);
   CHECK(released == 1, "a task that has run is not released");
   kk_task_release(&ordinary[61].task, job_release);
   CHECK(released == 1, "a queued task is released before it ran");

   hold = false;
   kk_task_finish(&ordinary[0].task);
   CHECK(!ordinary[0].urgent_at_start && ordinary[0].urgent_at_end, "raised while running: urgent %d, then %d",
         ordinary[0].urgent_at_start, ordinary[0].urgent_at_end);
   kk_task_drain(&device);
   CHECK(running == 0 && released == 2, "after the drain %d run, %d released", running, released);

   /* Every thread for ordinary tasks is taken, so the inner task stays queued */
   static struct kk_task outer;
   static struct job others[8];
   const int other_device = 0;
   hold = true;
   kk_task_start(&outer, outer_run, (void *)&device, &device, false);
   for (int i = 0; i < threads - 2; i++) {
      others[i].blocks = true;
      kk_task_start(&others[i].task, job_run, &others[i], &other_device, false);
   }
   CHECK(wait_for(&running, (int)threads - 1), "%d of %ld tasks run", running, threads - 1);
   outer_go = true;
   while (!inner_queued)
      nap();
   kk_task_drain(&device);
   CHECK(inner.position != 0, "the drain dropped a task a running one waits for");
   hold = false;
   kk_task_drain(&other_device);
   kk_task_pool_stop();
   printf("task_queue: %d failures\n", failures);
   return failures != 0;
}
