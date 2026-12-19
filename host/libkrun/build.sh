#!/bin/sh
# Build libkrun v1.19.8 + steamac patches for the macOS launcher.
#
#   host/libkrun/build.sh        build/refresh work/out/host/{lib,include}
#   host/libkrun/build.sh clean  drop the source/build tree (next build is from scratch)
#
# Inputs (all pinned):
#   libkrun        tag v1.19.8 (c4d283c2), github.com/libkrun/libkrun
#   patches/       applied in order (git format-patch series, see each header)
#   virglrenderer  host/virglrenderer/build.sh output in work/out/host (built first if
#                  missing); Venus over the steamac MoltenVK (host/moltenvk)
#   Rust           $RUST_TOOLCHAIN via rustup (deps need >= 1.87)
#   libepoxy       host/libepoxy/build.sh output (built first if missing)
#   Homebrew       dtc, xz, lld (init cross-link), pkgconf
#
# Features: make GPU=1 BLK=1 NET=1 INPUT=1 SND=1. v1.19.8 has no TIMESYNC make flag (the
# vsock timesync is always built). SND on macOS uses the CoreAudio virtio-snd backend from
# patch 0009 (no PipeWire); its debug knob STEAMAC_SND_DUMP=/path.wav records the playback
# guest PCM before speaker mapping (patch 0012 detects and routes output speakers).
# GPU also has the wmtr context type (patch 0013, capset 30) for a host executor library; it
# exists only with STEAMAC_WMTR=1 and a loadable STEAMAC_WMTR_LIB, so by default nothing changes.
# Patch 0014 logs the block id/path and concrete initialization error behind -EINVAL
# (STEAMAC-15), so inaccessible, locked and malformed disks are distinguishable.
# Patch 0015 adds a DisplayID timing when the legacy EDID clock cannot hold the
# requested refresh (e.g. 3840x2160 at 240 Hz); legacy modes retain their base EDID.
# Patch 0016 adds the required DisplayID 1.3 Display Parameters block while
# preserving the high-refresh timing bytes and legacy EDID output.
# Patch 0017 distinguishes local virtio-net socket bind failures from proxy connect
# failures, retaining endpoint paths and errno (STEAMAC-82: eth0 Binding(ENOSPC)
# was ambiguous). It does not retry or change activation failure behavior.
# Patch 0018 exposes a non-realtime guest playback tap for Moonlight, before host
# volume/mute and physical speaker mapping; unregister waits for pending delivery.
# Patch 0019 isolates microphone/TCC work from playback and virtio's control queue.
# Capture START has a 200 ms deadline and returns IO_ERR on device/permission failure;
# late starts are canceled, STOP never waits for HAL, RELEASE returns queued buffers.
# test/capture-guest.sh checks repeated capture failure/recovery and surviving playback
# inside a fresh throwaway VM; unavailable input is an ordinary logged audio error.
# Patch 0020 is upstream's 92d19994 from stable-1.19.x (after v1.19.8): without it the
# gpu unit tests of v1.19.8 do not compile.
# Patch 0021 replaces CaptureWorker's 1-slot sync_channel with a Mutex+Condvar
# mailbox so repeated STOP/RELEASE/PREPARE stops coalesce instead of failing the
# following START with "capture worker is busy" while AudioOutputUnitStop runs.
# Patch 0022 also adds the DisplayID timing when a side is above 4095 pixels, the base
# EDID's 12-bit limit (e.g. 5120x1440, #112). The base DTD keeps the largest mode with
# the same aspect ratio. Resizes accept up to 8192 pixels, Linux virtio-gpu's mode limit.
# v1.19.8 already has what patches 0001, 0002, 0004, 0005, 0006 and 0025 of the v1.19.6
# series added: VIRTIO_GPU_F_BLOB_ALIGNMENT, the SME mask on every vCPU, the virtio-input
# select/subsel and ABS_INFO fixes, the scanout-area read and imago 0.2.6.
# Patch 0023 logs a virtio-snd control request still running after the guest's 1 s timeout,
# while it is blocked, with the CoreAudio step it is in, and slow finished ones with their
# slowest step (STEAMAC-DA: PCM_PREPARE timeouts with no host line). It also creates the
# playback output unit while the guest boots: a cold CoreAudio took 2 s for it here, and the
# guest timed out its first PREPARE.
# Patch 0024 uses Hypervisor-backed guest RAM to avoid charging anonymous pages twice
# on macOS (libkrun#938). Free-page reporting uses the same backing when replacing blocks.
# Patch 0025 updates the macOS VMM test fixtures for the vCPU pause state and display API.
# Patch 0026 turns a capture START the host cannot honor (microphone permission denied,
# restricted or still pending, no input device) into a stream that records silence at its
# rate, as macOS gives an app without microphone access. 0019's IO_ERR put PipeWire's node
# into an error state, crashed WirePlumber and dropped the game's playback.
# Its STEAMAC_SND_CAPTURE_SILENCE=0 override is removed by 0028.
# Patch 0027 routes Neptune contexts to virglrenderer and advertises capset 7
# only when the experimental renderer supports it.
# Patch 0028 removes 0019's 200 ms capture START deadline and the cancellation of late
# starts (#177: an authorized microphone took 202-418 ms to start on an M1 Pro, so the
# stream stayed silent). START and STOP only queue a request for the capture worker; the
# stream records paced silence from START and switches to the microphone when the device
# is ready. Failed starts and a device that stops delivering are retried once a second.
# Only a successful, nonempty AudioUnitRender counts as input, even if callbacks continue.
#
# Output (work/out/host):
#   lib/libkrun.1.dylib      install_name @rpath/libkrun.1.dylib, ad-hoc signed
#   lib/libkrun.dylib        -> libkrun.1.dylib
#   lib/pkgconfig/libkrun.pc
#   include/libkrun.h, include/libkrun_display.h, include/libkrun_input.h
# Binaries using it need an rpath to work/out/host/lib (it also loads
# @rpath/libvirglrenderer.1.dylib and @rpath/libMoltenVK.dylib from there) and the
# com.apple.security.hypervisor entitlement. The virtio-gpu unit tests run after the build,
# the smoke test in test/ is built, signed and run at the end. test/resize-test.sh is a
# separate live check of krun_display_resize on a clone of the guest disk.
# Installed files are written next to their destination and renamed over it (new inode),
# never rewritten in place: a running VM may have the dylib mapped.
set -eu

REPO=https://github.com/libkrun/libkrun.git
TAG=v1.19.8
COMMIT=c4d283c233bc0ae1993c289ec2a1b4da2242f1f8
RUST_TOOLCHAIN=${RUST_TOOLCHAIN:-1.90.0}
BREW_DEPS="dtc xz lld pkgconf"
export MACOSX_DEPLOYMENT_TARGET=15.0 # rustc and cc build scripts inherit this target
MAKE_FLAGS="GPU=1 BLK=1 NET=1 INPUT=1 SND=1"

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/work/build/host-libkrun
src=$work/src
out=$root/work/out/host

if [ "${1:-}" = clean ]; then
	rm -rf "$work"
	exit 0
fi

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

# --- source at the pinned tag + patches (target/ and the auto-fetched Debian sysroot
#     for the init binary survive re-runs)
if [ ! -d "$src/.git" ]; then
	git init -q "$src"
	git -C "$src" remote add origin "$REPO"
fi
if ! git -C "$src" cat-file -e "$COMMIT^{commit}" 2> /dev/null; then
	git -C "$src" fetch -q --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG"
fi
test "$(git -C "$src" rev-parse "$TAG^{commit}")" = "$COMMIT"
git -C "$src" checkout -q -f --detach "$COMMIT"
git -C "$src" clean -q -fdx -e /target -e /linux-sysroot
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
	# shellcheck disable=SC2086
	make $MAKE_FLAGS
	make PREFIX="$out" libkrun.pc
	# Unit tests of the patched virtio-gpu code (EDID/display resize, blob scanouts).
	cd src/devices
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features gpu --lib -- virtio::gpu
	# Speaker detection/config consistency, PCM permutations, height routing and downmix.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features snd --test macos_audio
	# START/STOP never wait for the device; slow starts go live late, failed ones are retried.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features snd --test macos_capture
	# Silent capture is paced at the stream's rate, in whole frames.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features snd --test macos_capture_silence
	# A blocked control request is reported once while blocked, with its own step.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features snd --test macos_control_watchdog
	# A missing proxy identifies connect (not bind), its endpoint path and errno.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features net --lib -- missing_proxy_reports_connect_operation_and_peer_path
	# wmtr context type against a stand-in executor (fence order per ring, the WAITs of each
	# EXECBUFFER, blob limits and detach/reuse/footprint, host ABI version, executor start and
	# teardown, command checks).
	cd ../rutabaga_gfx
	cargo test -q --lib -- wmtr
)

# --- install (temp file + rename for every output)
lib=$out/lib/libkrun.1.dylib
cp "$src/target/release/libkrun.1.19.8.dylib" "$lib.tmp"
install_name_tool -id @rpath/libkrun.1.dylib "$lib.tmp"
codesign --force -s - "$lib.tmp"
mv -f "$lib.tmp" "$lib"
ln -sfh libkrun.1.dylib "$out/lib/libkrun.dylib.tmp"
mv -f "$out/lib/libkrun.dylib.tmp" "$out/lib/libkrun.dylib"
cp "$src/libkrun.pc" "$out/lib/pkgconfig/libkrun.pc.tmp"
mv -f "$out/lib/pkgconfig/libkrun.pc.tmp" "$out/lib/pkgconfig/libkrun.pc"
# Keep unchanged header timestamps so Swift can reuse its imported C module.
for h in libkrun.h libkrun_display.h libkrun_input.h; do
	[ ! -L "$out/include/$h" ] && cmp -s "$src/include/$h" "$out/include/$h" && continue
	cp "$src/include/$h" "$out/include/$h.tmp"
	mv -f "$out/include/$h.tmp" "$out/include/$h"
done

echo ">> $lib"
otool -L "$lib"

"$here/test/run.sh"
