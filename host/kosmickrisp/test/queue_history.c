/* STEAMAC-G: late Metal feedback must still report its own submitted work,
 * even if newer feedback has already filled the bounded completed history. */
#include "kk_queue_history.h"

#include <inttypes.h>
#include <stdio.h>

#define CHECK(condition) do { \
   if (!(condition)) { \
      fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); \
      exit(EXIT_FAILURE); \
   } \
} while (0)

static void
submit(struct kk_queue_history *history, uint64_t seq)
{
   const struct kk_cb_record cb = {
      .draws = (uint16_t)(442 + seq),
      .max_samples = seq == 1 ? 2 : 1,
   };
   kk_queue_history_add(history, seq, 1000 + seq, &cb);
}

static void
complete(struct kk_queue_history *history, uint64_t seq)
{
   struct kk_queue_record *r = kk_queue_history_complete(history, seq);
   if (!r || r->seq != seq || r->commit_ns != (int64_t)(1000 + seq) ||
       r->cb.draws != (uint16_t)(442 + seq) ||
       r->cb.max_samples != (seq == 1 ? 2 : 1)) {
      fprintf(stderr, "FAIL missing or mismatched workload for feedback %" PRIu64 "\n", seq);
      exit(EXIT_FAILURE);
   }
}

int
main(void)
{
   struct kk_queue_history history;
   kk_queue_history_init(&history);

   /* A release fault came 33 newer commits behind its queue head. Exercise
    * late feedback, out-of-order removals, and rebasing the append tail. */
   for (uint64_t seq = 1; seq <= 34; seq++)
      submit(&history, seq);
   complete(&history, 34);
   submit(&history, 35);
   for (uint64_t seq = 2; seq <= 33; seq++)
      complete(&history, seq);
   complete(&history, 35);
   complete(&history, 1);

   const struct kk_queue_record *oldest = kk_queue_history_recent(&history, 0);
   const struct kk_queue_record *latest =
      kk_queue_history_recent(&history, KK_QUEUE_RECENT_RECORDS - 1);
   CHECK(oldest != NULL && oldest->seq == 20);
   CHECK(latest != NULL && latest->seq == 1 && latest->cb.max_samples == 2);
   CHECK(kk_queue_history_complete(&history, 1) == NULL);

   submit(&history, 36);
   complete(&history, 36);
   kk_queue_history_finish(&history);
   puts("OK queue history: late feedback retained its workload");
   return 0;
}
