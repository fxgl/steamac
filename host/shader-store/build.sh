#!/bin/sh
# Build the launcher's shader store (host/shader-store, Rust) and run its tests.
#
#   host/shader-store/build.sh        build, test, install work/out/host/lib/libsteamac_shader_store.dylib
#                                     and work/out/host/include/steamac_shader_store.h
#   host/shader-store/build.sh clean  drop the cargo target directory
#
# One store per launcher process for the shaders of every graphics path: an SQLite index (WAL;
# the macOS SDK's libsqlite3, not a bundled copy) of (namespace, key) -> value, large values in
# files, CRC-32 checked, evicted by last use down to a budget. The launcher dlopens the dylib from
# its Frameworks and opens the store; the drivers in its process (KosmicKrisp, DXMT's host,
# MoltenVK) look the C functions up with dlsym(RTLD_DEFAULT, ...) and keep their own caches
# without it. tests/store.rs: values, namespaces, reopen, corruption (a miss, entry removed),
# a process killed mid-write (three rounds), eviction order and budget, accounting by game,
# 16 threads, two stores on one directory (two launchers), the C ABI.
#
# Inputs (pinned): Cargo.lock (--locked); Rust $RUST_TOOLCHAIN (host/libkrun's).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=$root/work/out/host
target=$root/work/build/host-shader-store
RUST_TOOLCHAIN=$(sed -n 's/^RUST_TOOLCHAIN=\${RUST_TOOLCHAIN:-\(.*\)}$/\1/p' "$root/host/libkrun/build.sh")
export MACOSX_DEPLOYMENT_TARGET=15.0

if [ "${1:-}" = clean ]; then
	rm -rf "$target"
	exit 0
fi

rustup toolchain list | grep -q "^$RUST_TOOLCHAIN-" ||
	rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal
export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
export CARGO_TARGET_DIR="$target"
# No rustc strip (see host/libkrun/build.sh: misaligned LINKEDIT with the macOS 27 SDK)
export CARGO_PROFILE_RELEASE_STRIP=false

cd "$here"
cargo build --release --locked
cargo test --release --locked -q 2>&1 | grep -E '^test result|FAILED|panicked' || true
cargo test --release --locked -q > /dev/null 2>&1 || { echo "shader-store tests failed" >&2; exit 1; }

mkdir -p "$out/lib" "$out/include"
lib=$out/lib/libsteamac_shader_store.dylib
cp "$target/release/libsteamac_shader_store.dylib" "$lib.tmp"
install_name_tool -id @rpath/libsteamac_shader_store.dylib "$lib.tmp"
codesign --force -s - "$lib.tmp"
mv "$lib.tmp" "$lib"
cp "$here/include/steamac_shader_store.h" "$out/include/steamac_shader_store.h"
if otool -L "$lib" | sed 1,2d | grep -qv -e '^[[:space:]]*/usr/lib/' -e '^[[:space:]]*/System/'; then
	echo "libsteamac_shader_store links non-system libraries:" >&2
	otool -L "$lib" >&2
	exit 1
fi
echo "built $lib"
