/* The launcher's shader store (host/shader-store, libsteamac_shader_store.dylib).
 *
 * One store per launcher process for every graphics path: values by (namespace, key), small ones in
 * an SQLite index (WAL), large ones in files, each checked with a CRC-32; evicted by last use down
 * to a budget. The launcher opens it and reports the game in focus; drivers loaded into the process
 * look the functions up with dlsym(RTLD_DEFAULT, ...) and use their own caches when
 * steamac_store_available is missing or returns 0. Thread-safe; puts are written in the background.
 *
 * Namespaces (engine and format, with the engine's version in the key): "kk-msl" (KosmicKrisp's
 * translated MSL), "kk-mtl4" (KosmicKrisp's Metal pipelines), "dxmt" (DXMT's converted shaders),
 * "mvk-msl" (MoltenVK). */
#ifndef STEAMAC_SHADER_STORE_H
#define STEAMAC_SHADER_STORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct steamac_store_stats {
   uint64_t entries;
   uint64_t bytes;
   uint64_t budget;
   uint64_t hits;
   uint64_t misses;
   uint64_t puts; /* accepted puts */
   uint64_t evicted;
   uint64_t corrupt;
};

/* One game's share (app 0: use outside a game) and one namespace's share */
struct steamac_store_app_usage {
   uint32_t app;
   uint64_t entries;
   uint64_t bytes;
};
struct steamac_store_namespace_usage {
   char ns[65];
   uint64_t entries;
   uint64_t bytes;
};

/* Launcher */
int32_t steamac_store_open(const char *dir, uint64_t budget_bytes);
void steamac_store_close(void);
void steamac_store_set_app(uint32_t steam_app_id);
void steamac_store_set_budget(uint64_t budget_bytes);
/* Both clears return 0 on commit, -1 on failure or without a store. */
int32_t steamac_store_clear(void);
int32_t steamac_store_clear_app(uint32_t steam_app_id);
int32_t steamac_store_stats(struct steamac_store_stats *out);
/* Fill up to cap entries, largest first; return how many there are (-1 without a store) */
int64_t steamac_store_usage_by_app(struct steamac_store_app_usage *out, size_t cap);
int64_t steamac_store_usage_by_namespace(struct steamac_store_namespace_usage *out, size_t cap);

/* Engines */
int32_t steamac_store_available(void);
/* 1 found (free the value with steamac_store_free), 0 not found, -1 invalid arguments */
int32_t steamac_store_get(const char *ns, const uint8_t *key, size_t key_len, uint8_t **value,
                          size_t *value_len);
void steamac_store_free(uint8_t *value, size_t len);
/* 0 queued (or no store), -1 invalid arguments, -2 not queued (backlog full or writer closed).
 * Does not wait for the writer. Namespace <= 64 bytes, key 1..4096 bytes. */
int32_t steamac_store_put(const char *ns, const uint8_t *key, size_t key_len, const uint8_t *value,
                          size_t value_len);
void steamac_store_flush(void);

#ifdef __cplusplus
}
#endif

#endif
