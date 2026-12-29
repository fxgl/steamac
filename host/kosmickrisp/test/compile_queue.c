/* The order of KosmicKrisp's compile pool (src/kosmickrisp/vulkan/kk_compile_queue.c, KK 0109), without
 * Metal or Vulkan: which program a free worker takes next.
 *   - nothing queued; one program; equal costs in queue order;
 *   - cheapest first at the same time; aging: a large program is overtaken only until it has waited
 *     8 aging units more than a 256x smaller one (ties go in queue order);
 *   - urgent (a frame needs it) before everything; urgent ones by first need, not last; needing an urgent
 *     program again keeps its place; an unqueued program becomes urgent directly; one that no frame asked
 *     for in the last second goes behind those they still ask for, until they ask again; workers that
 *     are kept free for frames get urgent programs only;
 *   - devices that submitted within the active window before idle ones, at the boundary too; an idle
 *     device's urgent program before an active device's ordinary one; the best program over all devices;
 *   - removing (a thread compiles it itself) from the middle, the top and the end; a picked program can
 *     be queued again; a removed device's programs never come back;
 *   - allocation failures leave a program where it was; zero-byte MSL; 100,000 programs;
 *   - 200,000 random operations over 4 devices against a brute-force model, heap positions checked
 *     after every one.
 * Runs in the steamac Meson suite with kk_compile_queue.c. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "kk_compile_queue.h"

#define MS 1000000ll
#define AGE (500 * MS)
#define ACTIVE (1000 * MS)

static int failures;
static int checks;

#define CHECK(cond, ...)                                                                           \
   do {                                                                                            \
      checks++;                                                                                    \
      if (!(cond)) {                                                                               \
         failures++;                                                                               \
         printf("FAIL %s:%d: ", __func__, __LINE__);                                               \
         printf(__VA_ARGS__);                                                                      \
         printf("\n");                                                                             \
      }                                                                                            \
   } while (0)

struct prog {
   struct kk_compile_item item;
   int id;
   int src;
};

static struct kk_compile_sched sched;
static struct kk_compile_source srcs[4];

static void
setup(unsigned nsrc)
{
   kk_compile_sched_init(&sched, 0, AGE, ACTIVE);
   for (unsigned i = 0; i < nsrc; i++) {
      kk_compile_source_init(&srcs[i]);
      kk_compile_source_add(&sched, &srcs[i]);
   }
}

static void
teardown(unsigned nsrc)
{
   for (unsigned i = 0; i < nsrc; i++) {
      while (kk_compile_source_pop(&srcs[i]) != NULL)
         ;
      kk_compile_source_remove(&srcs[i]);
      kk_compile_source_finish(&srcs[i]);
   }
}

static bool only_urgent;

static struct prog *
pick(int64_t now)
{
   struct kk_compile_source *src = NULL;
   struct kk_compile_item *item = kk_compile_sched_pick(&sched, now, only_urgent, &src);
   if (item == NULL)
      return NULL;
   struct prog *p = (struct prog *)((char *)item - offsetof(struct prog, item));
   CHECK(src == &srcs[p->src], "program %d picked with the wrong source", p->id);
   CHECK(!item->queued, "picked program %d still marked queued", p->id);
   return p;
}

static int
pick_id(int64_t now)
{
   struct prog *p = pick(now);
   return p != NULL ? p->id : -1;
}

static void
queue(struct prog *p, int id, int src, uint32_t bytes, int64_t t)
{
   memset(p, 0, sizeof(*p));
   p->id = id;
   p->src = src;
   CHECK(kk_compile_sched_queue(&sched, &srcs[src], &p->item, bytes, t), "queue %d", id);
}

static void
test_empty(void)
{
   setup(2);
   struct kk_compile_source *src = &srcs[0];
   CHECK(kk_compile_sched_pick(&sched, 0, false, &src) == NULL, "picked from empty heaps");
   CHECK(src == NULL, "source set without a program");
   teardown(2);
}

static void
test_single_and_requeue(void)
{
   setup(1);
   struct prog a;
   queue(&a, 1, 0, 4096, 0);
   CHECK(kk_compile_source_count(&srcs[0]) == 1, "count %u", kk_compile_source_count(&srcs[0]));
   CHECK(pick_id(0) == 1, "single program");
   CHECK(kk_compile_source_count(&srcs[0]) == 0, "count after pick");
   CHECK(pick_id(0) == -1, "picked twice");
   /* queued again after it was picked (a failed compile is not retried, but the item allows it) */
   CHECK(kk_compile_sched_queue(&sched, &srcs[0], &a.item, 4096, 10), "requeue");
   CHECK(pick_id(10) == 1, "requeued program");
   teardown(1);
}

static void
test_fifo_equal_cost(void)
{
   setup(1);
   struct prog p[8];
   for (int i = 0; i < 8; i++)
      queue(&p[i], i, 0, 8192, 0); /* the same time and size: queue order decides */
   for (int i = 0; i < 8; i++)
      CHECK(pick_id(0) == i, "equal keys out of queue order at %d", i);
   for (int i = 0; i < 8; i++)
      queue(&p[i], i, 0, 8192, i * MS);
   for (int i = 0; i < 8; i++)
      CHECK(pick_id(10 * MS) == i, "equal cost, later queued first at %d", i);
   teardown(1);
}

static void
test_cheapest_first(void)
{
   setup(1);
   static const uint32_t sizes[] = {1u << 20, 1u << 10, 1u << 16, 1u << 12, 1u << 14, 1u << 18};
   static const int order[] = {1, 3, 4, 2, 5, 0};
   struct prog p[6];
   for (int i = 0; i < 6; i++)
      queue(&p[i], i, 0, sizes[i], 0);
   for (int i = 0; i < 6; i++)
      CHECK(pick_id(0) == order[i], "position %d: want %d", i, order[i]);
   teardown(1);
}

static void
test_aging(void)
{
   /* log2(1 MiB) - log2(4 KiB) = 8 aging units */
   static const struct {
      int64_t small_after;
      int first;
   } cases[] = {
      {0, 2},
      {7 * AGE + AGE / 2, 2},
      {8 * AGE - 1, 2},
      {8 * AGE, 1}, /* equal keys: the one queued first */
      {8 * AGE + 1, 1},
      {20 * AGE, 1},
   };
   for (unsigned c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
      setup(1);
      struct prog big, small;
      queue(&big, 1, 0, 1u << 20, 1000 * MS);
      queue(&small, 2, 0, 1u << 12, 1000 * MS + cases[c].small_after);
      const int64_t now = 1000 * MS + cases[c].small_after;
      CHECK(pick_id(now) == cases[c].first, "small queued %lld ms after: want %d first",
            (long long)(cases[c].small_after / MS), cases[c].first);
      teardown(1);
   }
}

static void
test_urgent(void)
{
   setup(1);
   struct prog small_old, big, a, b;
   queue(&small_old, 1, 0, 64, 0);         /* cheapest and oldest */
   queue(&big, 2, 0, 1u << 22, 50 * MS);   /* a frame will need it */
   queue(&a, 3, 0, 8192, 60 * MS);
   queue(&b, 4, 0, 8192, 70 * MS);
   CHECK(kk_compile_sched_urgent(&sched, &srcs[0], &big.item, 0, 100 * MS), "urgent big");
   CHECK(big.item.level == KK_COMPILE_URGENT && big.item.needed_ns == 100 * MS, "big urgent state");
   CHECK(pick_id(100 * MS) == 2, "urgent before a cheaper, older ordinary program");
   CHECK(pick_id(100 * MS) == 1, "then the ordinary ones");

   /* urgent ones by first need: a then b needed, a needed again later keeps its place */
   CHECK(kk_compile_sched_urgent(&sched, &srcs[0], &a.item, 0, 200 * MS), "urgent a");
   CHECK(kk_compile_sched_urgent(&sched, &srcs[0], &b.item, 0, 210 * MS), "urgent b");
   CHECK(kk_compile_sched_urgent(&sched, &srcs[0], &a.item, 0, 300 * MS), "urgent a again");
   CHECK(a.item.needed_ns == 200 * MS, "needing again moved the first need to %lld",
         (long long)a.item.needed_ns);
   CHECK(pick_id(300 * MS) == 3, "first needed first (not a stack)");
   CHECK(pick_id(300 * MS) == 4, "then the next needed");
   CHECK(pick_id(300 * MS) == -1, "drained");

   /* a program that was never queued (compiled lazily) becomes urgent directly */
   struct prog lazy;
   memset(&lazy, 0, sizeof(lazy));
   lazy.id = 5;
   CHECK(kk_compile_sched_urgent(&sched, &srcs[0], &lazy.item, 12345, 400 * MS), "urgent lazy");
   CHECK(lazy.item.queued && lazy.item.msl_bytes == 12345 && lazy.item.queued_ns == 400 * MS &&
            lazy.item.needed_ns == 400 * MS,
         "lazy program state");
   CHECK(pick_id(400 * MS) == 5, "lazy urgent picked");

   /* among urgent ones the cheaper goes first when needed at the same time */
   struct prog u1, u2;
   queue(&u1, 6, 0, 1u << 20, 500 * MS);
   queue(&u2, 7, 0, 1u << 10, 500 * MS);
   kk_compile_sched_urgent(&sched, &srcs[0], &u1.item, 0, 600 * MS);
   kk_compile_sched_urgent(&sched, &srcs[0], &u2.item, 0, 600 * MS);
   CHECK(pick_id(600 * MS) == 7, "urgent: cheaper first at the same need time");
   CHECK(pick_id(600 * MS) == 6, "urgent: then the expensive one");
   teardown(1);
}

static void
test_wanted(void)
{
   const int64_t W = KK_COMPILE_WANTED_NS;
   setup(2);
   struct prog away, seen, other;
   queue(&away, 1, 0, 64, 0); /* needed first and cheapest, but the camera turned away */
   queue(&seen, 2, 0, 1u << 20, 0);
   queue(&other, 3, 1, 1u << 20, 0);
   kk_compile_sched_urgent(&sched, &srcs[0], &away.item, 0, 10 * MS);
   kk_compile_sched_urgent(&sched, &srcs[0], &seen.item, 0, 20 * MS);
   for (int64_t t = 20 * MS; t <= 10 * MS + W + MS; t += 16 * MS)
      kk_compile_sched_urgent(&sched, &srcs[0], &seen.item, 0, t);
   int64_t now = 10 * MS + W + MS;
   srcs[0].last_submit_ns = now;
   only_urgent = true;
   CHECK(pick_id(now) == 2, "what a frame no longer asks for went first");
   CHECK(pick_id(now) == -1, "a worker kept for frames took something else");
   CHECK(away.item.queued && away.item.level == KK_COMPILE_NORMAL, "the program is not queued any more");
   CHECK(away.item.needed_ns == 10 * MS, "its first need is lost");

   /* asked for again: urgent, with the place of its first need */
   queue(&seen, 2, 0, 64, now);
   kk_compile_sched_urgent(&sched, &srcs[0], &seen.item, 0, now);
   kk_compile_sched_urgent(&sched, &srcs[0], &away.item, 0, now + MS);
   CHECK(pick_id(now + MS) == 1, "asked for again, but behind a later need");
   CHECK(pick_id(now + MS) == 2, "then the other one");
   only_urgent = false;
   CHECK(pick_id(now + MS) == 3, "a worker for everything takes the rest");

   /* exactly W old is still wanted */
   queue(&away, 1, 0, 64, now);
   queue(&seen, 2, 0, 1u << 20, now);
   kk_compile_sched_urgent(&sched, &srcs[0], &seen.item, 0, now);
   CHECK(pick_id(now + W) == 2, "dropped at the boundary");
   CHECK(pick_id(now + W) == 1, "the cheap ordinary one");
   teardown(2);
}

static void
test_active_devices(void)
{
   const int64_t now = 10000 * MS;
   static const struct {
      int64_t submitted_ago; /* -1: never */
      int first;
   } cases[] = {
      {0, 1},
      {ACTIVE / 2, 1},
      {ACTIVE, 1},      /* the boundary still counts as on screen */
      {ACTIVE + 1, 2},  /* idle: both idle, the cheaper and older idle one wins */
      {-1, 2},
   };
   for (unsigned c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
      setup(2);
      struct prog on_screen, idle;
      queue(&on_screen, 1, 0, 1u << 18, now - 10 * MS);
      queue(&idle, 2, 1, 1u << 10, now - 100 * MS); /* cheaper and older, on an idle device */
      srcs[0].last_submit_ns = cases[c].submitted_ago < 0 ? 0 : now - cases[c].submitted_ago;
      srcs[1].last_submit_ns = 0;
      CHECK(pick_id(now) == cases[c].first, "device submitted %lld ms ago: want %d",
            (long long)(cases[c].submitted_ago / MS), cases[c].first);
      teardown(2);
   }

   /* an idle device's urgent program goes before an active device's ordinary one */
   setup(2);
   struct prog active_normal, idle_urgent;
   queue(&active_normal, 1, 0, 64, now - 900 * MS);
   queue(&idle_urgent, 2, 1, 1u << 20, now);
   srcs[0].last_submit_ns = now;
   kk_compile_sched_urgent(&sched, &srcs[1], &idle_urgent.item, 0, now);
   CHECK(pick_id(now) == 2, "urgent on an idle device first");
   CHECK(pick_id(now) == 1, "then the active device's");
   teardown(2);

   /* the best program over all devices, whichever device it is on */
   setup(3);
   struct prog p[9];
   for (int i = 0; i < 9; i++)
      queue(&p[i], i, i % 3, (uint32_t)(1u << (10 + (i * 7) % 9)), 0);
   int last_bytes = 0;
   for (int i = 0; i < 9; i++) {
      struct prog *got = pick(0);
      CHECK(got != NULL && (int)got->item.msl_bytes >= last_bytes, "not cheapest first over devices");
      if (got != NULL)
         last_bytes = (int)got->item.msl_bytes;
   }
   teardown(3);
}

static void
test_remove(void)
{
   setup(1);
   struct prog p[16];
   for (int i = 0; i < 16; i++)
      queue(&p[i], i, 0, (uint32_t)(1024 * (i + 1)), 0);
   kk_compile_sched_remove(&srcs[0], &p[7].item);  /* middle */
   kk_compile_sched_remove(&srcs[0], &p[0].item);  /* top */
   kk_compile_sched_remove(&srcs[0], &p[15].item); /* last */
   CHECK(!p[7].item.queued && !p[0].item.queued && !p[15].item.queued, "removed still queued");
   for (int i = 1; i < 15; i++) {
      if (i == 7)
         continue;
      CHECK(pick_id(0) == i, "after removals want %d", i);
   }
   CHECK(pick_id(0) == -1, "removed programs came back");

   /* an urgent one removed */
   queue(&p[0], 0, 0, 1024, 0);
   kk_compile_sched_urgent(&sched, &srcs[0], &p[0].item, 0, 0);
   kk_compile_sched_remove(&srcs[0], &p[0].item);
   CHECK(pick_id(0) == -1, "removed urgent program came back");
   teardown(1);
}

static void
test_device_teardown(void)
{
   setup(2);
   struct prog p[10];
   for (int i = 0; i < 10; i++)
      queue(&p[i], i, i % 2, 4096, i);
   kk_compile_sched_urgent(&sched, &srcs[1], &p[3].item, 0, 20);
   int popped = 0;
   struct kk_compile_item *item;
   while ((item = kk_compile_source_pop(&srcs[1])) != NULL) {
      CHECK(!item->queued, "popped program still queued");
      popped++;
   }
   CHECK(popped == 5, "popped %d of 5", popped);
   kk_compile_source_remove(&srcs[1]);
   kk_compile_source_finish(&srcs[1]);
   for (int i = 0; i < 5; i++) {
      struct prog *got = pick(100);
      CHECK(got != NULL && got->src == 0, "a removed device's program was picked");
   }
   CHECK(pick_id(100) == -1, "programs left after the device went");
   while (kk_compile_source_pop(&srcs[0]) != NULL)
      ;
   kk_compile_source_remove(&srcs[0]);
   kk_compile_source_finish(&srcs[0]);
   /* a device added again after its removal */
   kk_compile_source_init(&srcs[1]);
   kk_compile_source_add(&sched, &srcs[1]);
   queue(&p[1], 1, 1, 4096, 0);
   CHECK(pick_id(0) == 1, "re-added device");
   kk_compile_source_remove(&srcs[1]);
   kk_compile_source_finish(&srcs[1]);
}

static int fail_allocations;

static void *
failing_realloc(void *ptr, size_t size)
{
   if (fail_allocations)
      return NULL;
   return realloc(ptr, size);
}

static void
test_allocation_failure(void)
{
   kk_compile_queue_realloc = failing_realloc;

   setup(1);
   struct prog a, b;
   memset(&a, 0, sizeof(a));
   fail_allocations = 1;
   CHECK(!kk_compile_sched_queue(&sched, &srcs[0], &a.item, 4096, 0), "queued without memory");
   CHECK(!a.item.queued, "marked queued without memory");
   CHECK(!kk_compile_sched_urgent(&sched, &srcs[0], &a.item, 4096, 0), "urgent without memory");
   CHECK(!a.item.queued, "marked queued (urgent) without memory");
   fail_allocations = 0;

   queue(&a, 1, 0, 4096, 0); /* the normal heap has room now, the urgent one none */
   fail_allocations = 1;
   CHECK(!kk_compile_sched_urgent(&sched, &srcs[0], &a.item, 0, 10), "urgent without memory (queued)");
   CHECK(a.item.queued && a.item.level == KK_COMPILE_NORMAL && a.item.needed_ns == 0,
         "a failed urgent moved the program");
   /* growth past the first allocation fails, the 64 that fit are fine */
   static struct prog many[65];
   int queued = 0;
   for (int i = 0; i < 65; i++) {
      memset(&many[i], 0, sizeof(many[i]));
      many[i].id = 100 + i;
      if (kk_compile_sched_queue(&sched, &srcs[0], &many[i].item, 4096, 1))
         queued++;
   }
   CHECK(queued == 63, "queued %d with the heap full at 64 (1 already in it)", queued);
   fail_allocations = 0;
   CHECK(pick_id(10) == 1, "the program stayed pickable");
   int picked = 0;
   while (pick(10) != NULL)
      picked++;
   CHECK(picked == 63, "picked %d of 63", picked);
   (void)b;
   teardown(1);

   kk_compile_queue_realloc = realloc;
}

static void
test_zero_bytes(void)
{
   setup(1);
   struct prog z, one;
   queue(&z, 1, 0, 0, 0);
   queue(&one, 2, 0, 1, 0);
   CHECK(isfinite(z.item.key), "key of an empty MSL %f", z.item.key);
   CHECK(z.item.key == one.item.key, "0 bytes counts as 1");
   CHECK(pick_id(0) == 1 && pick_id(0) == 2, "queue order for equal keys");
   teardown(1);
}

static void
test_many(void)
{
   enum { N = 100000 };
   setup(1);
   struct prog *p = calloc(N, sizeof(*p));
   unsigned seed = 1;
   for (int i = 0; i < N; i++) {
      seed = seed * 1103515245u + 12345u;
      queue(&p[i], i, 0, 1u + (seed >> 8) % (1u << 20), (int64_t)(seed % 1000) * MS);
   }
   double last = -INFINITY;
   int count = 0;
   struct prog *got;
   while ((got = pick(0)) != NULL) {
      if (got->item.key < last) {
         CHECK(0, "out of order at %d", count);
         break;
      }
      last = got->item.key;
      count++;
   }
   CHECK(count == N, "picked %d of %d", count, N);
   free(p);
   teardown(1);
}

/* Brute force: the best queued program by (level/activity rank, key, seq) */
static unsigned
model_rank(const struct prog *p, int64_t now)
{
   if (p->item.level == KK_COMPILE_URGENT && now - p->item.wanted_ns <= KK_COMPILE_WANTED_NS)
      return 0;
   const int64_t s = srcs[p->src].last_submit_ns;
   return s != 0 && now - s <= ACTIVE ? 1 : 2;
}

static void
check_heaps(void)
{
   for (unsigned s = 0; s < 4; s++) {
      for (unsigned l = 0; l < KK_COMPILE_LEVELS; l++) {
         const struct kk_compile_heap *h = &srcs[s].heap[l];
         for (uint32_t i = 0; i < h->count; i++) {
            const struct kk_compile_item *it = h->items[i];
            if (it->index != i || it->level != l || !it->queued) {
               CHECK(0, "heap %u/%u slot %u: index %u level %u queued %d", s, l, i, it->index,
                     it->level, it->queued);
               return;
            }
            if (i > 0) {
               const struct kk_compile_item *parent = h->items[(i - 1) / 2];
               if (it->key < parent->key || (it->key == parent->key && it->seq < parent->seq)) {
                  CHECK(0, "heap %u/%u slot %u above its parent", s, l, i);
                  return;
               }
            }
         }
      }
   }
}

static void
test_random_against_model(void)
{
   enum { N = 2000, OPS = 200000 };
   setup(4);
   struct prog *p = calloc(N, sizeof(*p));
   for (int i = 0; i < N; i++) {
      p[i].id = i;
      p[i].src = i % 4;
   }
   unsigned seed = 7;
   int64_t now = 0;
   int mismatches = 0;
   for (int op = 0; op < OPS && mismatches == 0; op++) {
      seed = seed * 1664525u + 1013904223u;
      now += (seed >> 20) % (20 * MS);
      struct prog *x = &p[(seed >> 4) % N];
      switch ((seed >> 28) % 8) {
      case 0:
      case 1:
      case 2:
         if (!x->item.queued)
            kk_compile_sched_queue(&sched, &srcs[x->src], &x->item, 1u + (seed % (1u << 21)), now);
         break;
      case 3:
         kk_compile_sched_urgent(&sched, &srcs[x->src], &x->item, 1u + (seed % (1u << 21)), now);
         break;
      case 4:
         if (x->item.queued)
            kk_compile_sched_remove(&srcs[x->src], &x->item);
         break;
      case 5:
         srcs[(seed >> 8) % 4].last_submit_ns = now;
         break;
      default: {
         const struct prog *want = NULL;
         unsigned want_rank = 3;
         for (int i = 0; i < N; i++) {
            const struct prog *c = &p[i];
            if (!c->item.queued)
               continue;
            const unsigned r = model_rank(c, now);
            if (want == NULL || r < want_rank ||
                (r == want_rank && (c->item.key < want->item.key ||
                                    (c->item.key == want->item.key && c->item.seq < want->item.seq)))) {
               want = c;
               want_rank = r;
            }
         }
         only_urgent = (seed >> 12) % 4 == 0;
         if (only_urgent && want_rank != 0)
            want = NULL;
         struct prog *got = pick(now);
         only_urgent = false;
         if (got != want) {
            CHECK(0, "op %d: picked %d, model %d", op, got ? got->id : -1, want ? want->id : -1);
            mismatches++;
         }
         break;
      }
      }
      if ((op & 1023) == 0)
         check_heaps();
   }
   check_heaps();
   free(p);
   teardown(4);
}

int
main(void)
{
   test_empty();
   test_single_and_requeue();
   test_fifo_equal_cost();
   test_cheapest_first();
   test_aging();
   test_urgent();
   test_wanted();
   test_active_devices();
   test_remove();
   test_device_teardown();
   test_allocation_failure();
   test_zero_bytes();
   test_many();
   test_random_against_model();
   printf("compile_queue: %d checks, %d failures\n", checks, failures);
   return failures != 0;
}
