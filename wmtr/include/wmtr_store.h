/* DXMT's shader cache in the launcher's shader store (src/wmtr_store.m). */
#ifndef WMTR_STORE_H
#define WMTR_STORE_H

#include <stdbool.h>

/* The launcher process opened its shader store (host/shader-store) */
bool wmtr_store_available(void);

/* Runs DXMT's cache call (115-118) against the store; false when it is DXMT's own to run (no store,
 * or a cache object DXMT's implementation created) */
bool wmtr_store_cache_call(unsigned call, void *params);

#endif
