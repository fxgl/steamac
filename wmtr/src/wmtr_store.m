/* DXMT's shader cache (calls 115-118: CacheReader/CacheWriter) in the launcher's shader store
 * (host/shader-store, namespace "dxmt"): one budget and eviction by last use with KosmicKrisp's and
 * every other graphics path's shaders, instead of DXMT's own SQLite files under the user cache
 * directory, which grow without a limit. The store's C functions are found with
 * dlsym(RTLD_DEFAULT, ...) in the launcher process; without them (tests, standalone use) the calls go
 * to DXMT's own implementation (unix/cache.c), unchanged.
 *
 * A store key is the cache's version (8 bytes, little-endian), its path (DXMT names it after the
 * game's executable) with a NUL, then DXMT's key. Values are DXMT's bytes as they are. */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <pthread.h>
#include <string.h>

#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "wmtr_store.h"

#define STORE_NAMESPACE "dxmt"

static struct {
  int32_t (*available)(void);
  int32_t (*get)(const char *ns, const uint8_t *key, size_t key_len, uint8_t **value, size_t *value_len);
  void (*free)(uint8_t *value, size_t len);
  int32_t (*put)(const char *ns, const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len);
} store;
static pthread_once_t store_once = PTHREAD_ONCE_INIT;

static void
store_resolve(void) {
  store.available = dlsym(RTLD_DEFAULT, "steamac_store_available");
  store.get = dlsym(RTLD_DEFAULT, "steamac_store_get");
  store.free = dlsym(RTLD_DEFAULT, "steamac_store_free");
  store.put = dlsym(RTLD_DEFAULT, "steamac_store_put");
  if (!store.available || !store.get || !store.free || !store.put)
    memset(&store, 0, sizeof(store));
}

bool
wmtr_store_available(void) {
  pthread_once(&store_once, store_resolve);
  return store.available && store.available() == 1;
}

/* What CacheReader_alloc_init / CacheWriter_alloc_init return when the store takes DXMT's cache */
@interface WmtrStoreCache : NSObject {
@public
  NSData *prefix;
}
@end

@implementation WmtrStoreCache
- (void)dealloc {
  [prefix release];
  [super dealloc];
}
@end

static NSData *
store_key(WmtrStoreCache *cache, const void *key, uint64_t key_length) {
  NSMutableData *k = [NSMutableData dataWithData:cache->prefix];
  [k appendBytes:key length:key_length];
  return k;
}

bool
wmtr_store_cache_call(unsigned call, void *params) {
  if (!wmtr_store_available())
    return false;
  switch (call) {
  case 115: /* CacheReader_alloc_init */
  case 117: /* CacheWriter_alloc_init */ {
    struct unixcall_cache_alloc_init *p = params;
    const char *path = p->path.ptr ? p->path.ptr : "";
    uint8_t version[8];
    for (int i = 0; i < 8; i++)
      version[i] = (uint8_t)(p->version >> (8 * i));
    NSMutableData *prefix = [NSMutableData dataWithBytes:version length:sizeof(version)];
    [prefix appendBytes:path length:strlen(path) + 1];
    WmtrStoreCache *cache = [[WmtrStoreCache alloc] init];
    cache->prefix = [prefix retain];
    p->ret_cache = (obj_handle_t)cache;
    return true;
  }
  case 116: /* CacheReader_get */ {
    struct unixcall_cache_get *p = params;
    id cache = (id)p->cache;
    if (!cache || ![cache isKindOfClass:[WmtrStoreCache class]])
      return false;
    p->ret_data = 0;
    @autoreleasepool {
      NSData *key = store_key(cache, p->key.ptr, p->key_length);
      uint8_t *value = NULL;
      size_t len = 0;
      if (store.get(STORE_NAMESPACE, key.bytes, key.length, &value, &len) == 1) {
        /* As DXMT's: a new dispatch_data_t with a copy (DISPATCH_DATA_DESTRUCTOR_DEFAULT) */
        p->ret_data = (obj_handle_t)dispatch_data_create(value, len, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        store.free(value, len);
      }
    }
    return true;
  }
  case 118: /* CacheWriter_set */ {
    struct unixcall_cache_set *p = params;
    id cache = (id)p->cache;
    if (!cache || ![cache isKindOfClass:[WmtrStoreCache class]])
      return false;
    dispatch_data_t value = (dispatch_data_t)p->value_data;
    if (!value)
      return true;
    @autoreleasepool {
      NSData *key = store_key(cache, p->key.ptr, p->key_length);
      const void *bytes = NULL;
      size_t len = 0;
      dispatch_data_t flat = dispatch_data_create_map(value, &bytes, &len);
      store.put(STORE_NAMESPACE, key.bytes, key.length, bytes, len);
      dispatch_release(flat);
    }
    return true;
  }
  default:
    return false;
  }
}
