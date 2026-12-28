/* #226: equal MSL texts are one copy that lives as long as its last reference, also while threads
 * create, reference and drop the same texts. */
#include "kk_msl_text.h"

#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition) do { \
   if (!(condition)) { \
      fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); \
      exit(EXIT_FAILURE); \
   } \
} while (0)

#define THREADS 8
#define TEXTS 16
#define ROUNDS 100000

static size_t
format_text(char *out, size_t size, unsigned i)
{
   return (size_t)snprintf(out, size, "#include <metal_stdlib>\nkernel void main_%u() {}\n", i);
}

static void *
churn(void *arg)
{
   unsigned seed = (unsigned)(uintptr_t)arg + 1u;
   const char *held[TEXTS] = {NULL};
   for (unsigned r = 0; r < ROUNDS; r++) {
      seed = seed * 1103515245u + 12345u;
      const unsigned i = (seed >> 16) % TEXTS;
      if (held[i] == NULL) {
         char expected[128];
         const size_t length = format_text(expected, sizeof(expected), i);
         held[i] = kk_msl_text_get(expected, length);
         CHECK(held[i] != NULL && kk_msl_text_length(held[i]) == length);
         const char *second = kk_msl_text_ref(held[i]);
         kk_msl_text_unref(held[i]);
         CHECK(strcmp(second, expected) == 0);
      } else {
         kk_msl_text_unref(held[i]);
         held[i] = NULL;
      }
   }
   for (unsigned i = 0; i < TEXTS; i++)
      kk_msl_text_unref(held[i]);
   return NULL;
}

int
main(void)
{
   char source[] = "fragment A";
   const char *a = kk_msl_text_get(source, strlen(source));
   const char *same = kk_msl_text_get("fragment A and more", strlen("fragment A"));
   const char *b = kk_msl_text_get("fragment B", strlen("fragment B"));
   CHECK(a != NULL && a != source && a == same && a != b);

   /* The caller's buffer may change, and the text stays until its last reference is gone */
   memset(source, 'x', sizeof(source) - 1);
   CHECK(kk_msl_text_ref(a) == a);
   kk_msl_text_unref(a);
   kk_msl_text_unref(a);
   CHECK(strcmp(same, "fragment A") == 0 && strcmp(b, "fragment B") == 0);
   CHECK(kk_msl_text_get("fragment A", strlen("fragment A")) == same);
   kk_msl_text_unref(same);

   blake3_hash digest;
   _mesa_blake3_compute("fragment A", strlen("fragment A"), digest);
   CHECK(memcmp(kk_msl_text_digest(same), digest, sizeof(digest)) == 0);
   kk_msl_text_unref(same);
   kk_msl_text_unref(b);

   const char *empty = kk_msl_text_get("", 0);
   CHECK(empty != NULL && *empty == '\0' && kk_msl_text_length(empty) == 0);
   kk_msl_text_unref(empty);
   CHECK(kk_msl_text_ref(NULL) == NULL && kk_msl_text_length(NULL) == 0);
   kk_msl_text_unref(NULL);

   pthread_t threads[THREADS];
   for (uintptr_t i = 0; i < THREADS; i++)
      CHECK(pthread_create(&threads[i], NULL, churn, (void *)i) == 0);
   for (unsigned i = 0; i < THREADS; i++)
      CHECK(pthread_join(threads[i], NULL) == 0);

   puts("OK   MSL texts: shared, kept until the last reference, across threads");
   return 0;
}
