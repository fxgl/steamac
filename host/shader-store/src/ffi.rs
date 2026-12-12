//! C ABI over one process-wide store. Every function catches panics: none may unwind into C.

use std::ffi::{c_char, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::ptr;
use std::sync::{Arc, RwLock};

use crate::store::{Stats, Store};

static STORE: RwLock<Option<Arc<Store>>> = RwLock::new(None);

fn current() -> Option<Arc<Store>> {
    STORE.read().ok()?.clone()
}

fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(fallback)
}

unsafe fn str_arg<'a>(s: *const c_char) -> Option<&'a str> {
    if s.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(s) }.to_str().ok()
}

unsafe fn bytes_arg<'a>(p: *const u8, len: usize) -> Option<&'a [u8]> {
    if p.is_null() {
        return if len == 0 { Some(&[]) } else { None };
    }
    Some(unsafe { std::slice::from_raw_parts(p, len) })
}

/// Opens (or creates) the store in `dir` with a budget in bytes, replacing an open one.
/// 0 on success, -1 on failure (the store stays closed).
///
/// # Safety
/// `dir` is a NUL-terminated UTF-8 path.
#[no_mangle]
pub unsafe extern "C" fn steamac_store_open(dir: *const c_char, budget: u64) -> i32 {
    guard(-1, || {
        let Some(dir) = (unsafe { str_arg(dir) }) else { return -1 };
        steamac_store_close();
        match Store::open(Path::new(dir), budget) {
            Ok(store) => {
                *STORE.write().unwrap() = Some(Arc::new(store));
                0
            }
            Err(e) => {
                eprintln!("shader-store: cannot open {dir}: {e}");
                -1
            }
        }
    })
}

/// Commits what is queued and closes the store; gets miss and puts are dropped afterwards
#[no_mangle]
pub extern "C" fn steamac_store_close() {
    guard((), || {
        let store = STORE.write().ok().and_then(|mut s| s.take());
        if let Some(store) = store {
            store.close();
        }
    })
}

/// 1 when a store is open
#[no_mangle]
pub extern "C" fn steamac_store_available() -> i32 {
    guard(0, || current().is_some() as i32)
}

/// The game in focus (Steam app ID, 0 for none): entries it reads or writes are counted to it
#[no_mangle]
pub extern "C" fn steamac_store_set_app(app: u32) {
    guard((), || {
        if let Some(s) = current() {
            s.set_app(app)
        }
    })
}

#[no_mangle]
pub extern "C" fn steamac_store_set_budget(budget: u64) {
    guard((), || {
        if let Some(s) = current() {
            s.set_budget(budget)
        }
    })
}

/// Looks up `key` in namespace `ns`. 1: found, *value (free with steamac_store_free) and
/// *value_len set; 0: not found (or no store); -1: invalid arguments.
///
/// # Safety
/// `ns` is NUL-terminated; `key` points to `key_len` bytes; `value` and `value_len` are writable.
#[no_mangle]
pub unsafe extern "C" fn steamac_store_get(
    ns: *const c_char,
    key: *const u8,
    key_len: usize,
    value: *mut *mut u8,
    value_len: *mut usize,
) -> i32 {
    guard(-1, || {
        if value.is_null() || value_len.is_null() {
            return -1;
        }
        unsafe {
            *value = ptr::null_mut();
            *value_len = 0;
        }
        let (Some(ns), Some(key)) = (unsafe { str_arg(ns) }, unsafe { bytes_arg(key, key_len) }) else {
            return -1;
        };
        let Some(store) = current() else { return 0 };
        match store.get(ns, key) {
            Ok(Some(v)) => {
                let boxed = v.into_boxed_slice();
                let len = boxed.len();
                let p = Box::into_raw(boxed) as *mut u8;
                unsafe {
                    *value = p;
                    *value_len = len;
                }
                1
            }
            Ok(None) => 0,
            Err(crate::store::Error::Invalid(_)) => -1,
            Err(e) => {
                eprintln!("shader-store: get failed: {e}");
                0
            }
        }
    })
}

/// Frees a value steamac_store_get returned
///
/// # Safety
/// `value`/`len` are exactly what steamac_store_get returned, freed once.
#[no_mangle]
pub unsafe extern "C" fn steamac_store_free(value: *mut u8, len: usize) {
    guard((), || {
        if !value.is_null() {
            drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(value, len)) });
        }
    })
}

/// Queues a copy without waiting for the writer. 0: queued or no store; -1: invalid;
/// -2: not queued because the write backlog is full or the writer has closed.
///
/// # Safety
/// `ns` is NUL-terminated; `key`/`value` point to `key_len`/`value_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn steamac_store_put(
    ns: *const c_char,
    key: *const u8,
    key_len: usize,
    value: *const u8,
    value_len: usize,
) -> i32 {
    guard(-1, || {
        let (Some(ns), Some(key), Some(value)) =
            (unsafe { str_arg(ns) }, unsafe { bytes_arg(key, key_len) }, unsafe { bytes_arg(value, value_len) })
        else {
            return -1;
        };
        let Some(store) = current() else { return 0 };
        match store.put(ns, key, value) {
            Ok(()) => 0,
            Err(crate::store::Error::Invalid(_)) => -1,
            Err(_) => -2,
        }
    })
}

/// Waits for queued writes and eviction. The writer logs any storage errors.
#[no_mangle]
pub extern "C" fn steamac_store_flush() {
    guard((), || {
        if let Some(s) = current() {
            s.flush()
        }
    })
}

/// Removes every entry. 0, or -1 without a store.
#[no_mangle]
pub extern "C" fn steamac_store_clear() -> i32 {
    guard(-1, || match current() {
        Some(s) => {
            s.clear();
            0
        }
        None => -1,
    })
}

/// Fills *out. 0, or -1 without a store (*out zeroed).
///
/// # Safety
/// `out` is writable.
#[no_mangle]
pub unsafe extern "C" fn steamac_store_stats(out: *mut Stats) -> i32 {
    guard(-1, || {
        if out.is_null() {
            return -1;
        }
        let stats = current().map(|s| s.stats());
        unsafe { *out = stats.unwrap_or_default() };
        if stats.is_some() {
            0
        } else {
            -1
        }
    })
}

/// One game's share of the store (steamac_store_usage_by_app); app 0: use outside a game
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AppUsage {
    pub app: u32,
    pub entries: u64,
    pub bytes: u64,
}

/// One namespace's share of the store (steamac_store_usage_by_namespace), NUL-terminated
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct NamespaceUsage {
    pub ns: [c_char; crate::store::NAMESPACE_MAX + 1],
    pub entries: u64,
    pub bytes: u64,
}

/// Fills up to `cap` entries of `out`, largest first, and returns how many there are (more than
/// `cap` when `out` was too small); -1 without a store.
///
/// # Safety
/// `out` points to `cap` writable entries (or is NULL with `cap` 0).
#[no_mangle]
pub unsafe extern "C" fn steamac_store_usage_by_app(out: *mut AppUsage, cap: usize) -> i64 {
    guard(-1, || {
        let Some(store) = current() else { return -1 };
        let Ok(rows) = store.usage_by_app() else { return -1 };
        for (i, (app, u)) in rows.iter().take(if out.is_null() { 0 } else { cap }).enumerate() {
            unsafe { *out.add(i) = AppUsage { app: *app, entries: u.entries, bytes: u.bytes } };
        }
        rows.len() as i64
    })
}

/// As steamac_store_usage_by_app, by namespace
///
/// # Safety
/// `out` points to `cap` writable entries (or is NULL with `cap` 0).
#[no_mangle]
pub unsafe extern "C" fn steamac_store_usage_by_namespace(out: *mut NamespaceUsage, cap: usize) -> i64 {
    guard(-1, || {
        let Some(store) = current() else { return -1 };
        let Ok(rows) = store.usage_by_namespace() else { return -1 };
        for (i, (ns, u)) in rows.iter().take(if out.is_null() { 0 } else { cap }).enumerate() {
            let mut name = [0 as c_char; crate::store::NAMESPACE_MAX + 1];
            for (dst, src) in name.iter_mut().zip(ns.bytes().take(crate::store::NAMESPACE_MAX)) {
                *dst = src as c_char;
            }
            unsafe { *out.add(i) = NamespaceUsage { ns: name, entries: u.entries, bytes: u.bytes } };
        }
        rows.len() as i64
    })
}

/// Removes the entries a game used last (0: those used outside a game). 0, or -1 without a store.
#[no_mangle]
pub extern "C" fn steamac_store_clear_app(app: u32) -> i32 {
    guard(-1, || match current() {
        Some(s) => {
            s.clear_app(app);
            0
        }
        None => -1,
    })
}
