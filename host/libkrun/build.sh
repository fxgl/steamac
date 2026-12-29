#!/bin/sh
# Build libkrun v2.0.0 + steamac patches for the macOS launcher.
#
#   host/libkrun/build.sh        build/refresh work/out/host/{lib,include}
#   host/libkrun/build.sh clean  drop the source/build tree (next build is from scratch)
#
# Builds the pinned upstream C ABI and applies the patches in order.
# SteamAC boots its own Linux kernel and initramfs, so it only needs libkrun.
#
# Output (work/out/host):
#   lib/libkrun.2.dylib      install_name @rpath/libkrun.2.dylib, ad-hoc signed
#   lib/libkrun.dylib        -> libkrun.2.dylib
#   lib/pkgconfig/libkrun.pc
#   include/libkrun.h, include/libkrun_steamac_gpu.h
# Binaries using it need an rpath to work/out/host/lib (it also loads
# @rpath/libvirglrenderer.1.dylib and @rpath/libMoltenVK.dylib from there) and the
# com.apple.security.hypervisor entitlement. The virtio-gpu unit tests run after the build,
# the smoke test in test/ is built, signed and run at the end. test/resize-test.sh is a
# separate live check of krun_display_resize on a clone of the guest disk.
# Installed files are written next to their destination and renamed over it (new inode),
# never rewritten in place: a running VM may have the dylib mapped.
set -eu

REPO=https://github.com/libkrun/libkrun.git
TAG=v2.0.0
COMMIT=35010041be248e17d662730b1869d249151918e2
RUTABAGA_VERSION=0.1.90
RUTABAGA_SHA256=70cb7d48fd9a6b612304826130dfa1d777f4c31a956d42f1a4045d24c7dd172f
# The ffier C bindings require if-let guards in match arms (Rust 1.95+).
RUST_TOOLCHAIN=${RUST_TOOLCHAIN:-1.100.1}
BREW_DEPS="pkgconf"
export MACOSX_DEPLOYMENT_TARGET=15.0 # rustc and cc build scripts inherit this target
FEATURES=blk,net,gpu-virglrenderer,input,snd,ffi

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/work/build/host-libkrun
src=$work/src
out=$root/work/out/host

if [ "${1:-}" = clean ]; then
	rm -rf "$work"
	exit 0
fi
inputs=$(python3 "$root/scripts/guest-artifacts.py" begin libkrun)

for dep in $BREW_DEPS; do
	brew list --versions "$dep" > /dev/null 2>&1 || brew install "$dep"
done
rustup toolchain list | grep -q "^$RUST_TOOLCHAIN-" ||
	rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal

if [ ! -f "$out/lib/libepoxy.0.dylib" ] || [ ! -f "$out/lib/pkgconfig/epoxy.pc" ]; then
	"$root/host/libepoxy/build.sh"
fi

if [ ! -f "$out/lib/pkgconfig/virglrenderer.pc" ]; then
	"$root/host/virglrenderer/build.sh"
fi

mkdir -p "$work" "$out/lib/pkgconfig" "$out/include"

# --- source at the pinned tag + patches (target/ survives re-runs)
if [ ! -d "$src/.git" ]; then
	git init -q "$src"
	git -C "$src" remote add origin "$REPO"
fi
if ! git -C "$src" cat-file -e "$COMMIT^{commit}" 2> /dev/null; then
	git -C "$src" fetch -q --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG"
fi
test "$(git -C "$src" rev-parse "$TAG^{commit}")" = "$COMMIT"
git -C "$src" checkout -q -f --detach "$COMMIT"
git -C "$src" clean -q -fdx -e /target

# Upstream uses the registry crate. Patch a checksum-verified local copy for macOS and WMTR.
archive=$work/rutabaga_gfx-$RUTABAGA_VERSION.crate
if [ ! -f "$archive" ]; then
	curl -fL --retry 3 -o "$archive.tmp" "https://static.crates.io/crates/rutabaga_gfx/rutabaga_gfx-$RUTABAGA_VERSION.crate"
	echo "$RUTABAGA_SHA256  $archive.tmp" | shasum -a 256 -c -
	mv -f "$archive.tmp" "$archive"
else
	echo "$RUTABAGA_SHA256  $archive" | shasum -a 256 -c -
fi
mkdir -p "$src/src/rutabaga_gfx"
tar -xf "$archive" -C "$src/src/rutabaga_gfx" --strip-components=1
for p in "$here"/patches/*.patch; do
	echo ">> applying $(basename "$p")"
	git -C "$src" apply "$p"
done

# --- build
(
	cd "$src"
	export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
	export PKG_CONFIG_PATH="$out/lib/pkgconfig"
	# Do not fall back to Homebrew bottles; Cargo also tracks this pkg-config environment.
	export PKG_CONFIG_LIBDIR="$out/lib/pkgconfig"
	# No rustc strip: its llvm-objcopy debuginfo strip leaves LC_SYMTAB.stroff 4-byte aligned,
	# which ld and dyld reject for images built against the macOS 27 SDK ("mis-aligned LINKEDIT
	# string pool"; rust-lang/rust#157750, fixed in LLVM by llvm/llvm-project#203680).
	export CARGO_PROFILE_RELEASE_STRIP=false
	# The offline license inventory also resolves the workspace's binding generators.
	cargo fetch --locked --target aarch64-apple-darwin
	cargo build --release --locked -p libkrun --features "$FEATURES"
	make PREFIX="$out" libkrun.pc
	# Use the same device features as the launcher for unit and integration tests.
	export RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib"
	cargo test -q --locked -p krun-devices --features "$FEATURES" --lib -- \
		display::edid virtio::gpu virtio::snd missing_proxy_reports_connect_operation_and_peer_path
	cargo test -q --locked -p krun-devices --features "$FEATURES" \
		--test macos_audio --test macos_capture --test macos_capture_silence --test macos_control_watchdog
	cargo test -q --locked -p libkrun --features "$FEATURES" --lib -- \
		parked_secondary_observes_pause_before_cpu_on preparing_resume_does_not_unpark_vcpu \
		macos_pause_returns_the_vmm_result control_retains_the_tap_until_cleared
	# wmtr context type against a stand-in executor (fence order per ring, the WAITs of each
	# EXECBUFFER, blob limits and detach/reuse/footprint, host ABI version, executor start and
	# teardown, command checks).
	cargo test -q --locked --manifest-path src/rutabaga_gfx/Cargo.toml --lib -- wmtr virgl_flags_preserve
)

# --- install (temp file + rename for every output)
lib=$out/lib/libkrun.2.dylib
cp "$src/target/release/libkrun.dylib" "$lib.tmp"
install_name_tool -id @rpath/libkrun.2.dylib "$lib.tmp"
codesign --force -s - "$lib.tmp"
mv -f "$lib.tmp" "$lib"
ln -sfh libkrun.2.dylib "$out/lib/libkrun.dylib.tmp"
mv -f "$out/lib/libkrun.dylib.tmp" "$out/lib/libkrun.dylib"
cp "$src/libkrun.pc" "$out/lib/pkgconfig/libkrun.pc.tmp"
mv -f "$out/lib/pkgconfig/libkrun.pc.tmp" "$out/lib/pkgconfig/libkrun.pc"
# Keep unchanged header timestamps so Swift can reuse its imported C module.
for h in libkrun.h libkrun_steamac_gpu.h; do
	[ ! -L "$out/include/$h" ] && cmp -s "$src/include/$h" "$out/include/$h" && continue
	cp "$src/include/$h" "$out/include/$h.tmp"
	mv -f "$out/include/$h.tmp" "$out/include/$h"
done

echo ">> $lib"
otool -L "$lib"

"$here/test/run.sh"
python3 "$root/scripts/guest-artifacts.py" finish libkrun "$inputs"
