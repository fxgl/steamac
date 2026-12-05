//! The launcher's shader store (libsteamac_shader_store.dylib): translated and compiled shaders of
//! every graphics path in one place, one budget, evicted by last use.
//!
//! The launcher opens it (`steamac_store_open`) and tells it which game is in focus; the drivers
//! loaded into the launcher's process (KosmicKrisp, DXMT's host, MoltenVK) find the functions
//! with `dlsym(RTLD_DEFAULT, ...)`, check `steamac_store_available`, and fall back to their own
//! caches when the store is missing (tests, standalone use) or not open. The C declarations are
//! in include/steamac_shader_store.h.

pub mod ffi;
pub mod store;

pub use store::{Error, Options, Result, Stats, Store, Usage};
