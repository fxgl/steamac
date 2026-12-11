#!/usr/bin/env bash
# Build the experimental Neptune payload for Proton 11 ARM64 on SteamAC.
# LLVM_MINGW supplies the Windows x64 compiler. STEAMAC_AARCH64_SYSROOT
# supplies ARM64 Linux glibc, libdrm, libxcb, xcb-dri3 and xcb-present.
set -euo pipefail

: "${LLVM_MINGW:?set LLVM_MINGW to an LLVM-MinGW toolchain directory}"
: "${STEAMAC_AARCH64_SYSROOT:?set STEAMAC_AARCH64_SYSROOT to an ARM64 Linux sysroot}"

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work="$root/work/build/guest-neptune"
src="$work/mesa"
client="$work/client"
out="$root/work/out/neptune-payload"
. "$here/source.env"

if [[ ! -d "$src/.git" ]]; then
    git init -q "$src"
fi
if ! git -C "$src" cat-file -e "$NEPTUNE_CLIENT_COMMIT^{commit}" 2>/dev/null; then
    git -C "$src" fetch -q --depth 1 "$NEPTUNE_CLIENT_REPO" "$NEPTUNE_CLIENT_COMMIT"
fi
git -C "$src" checkout -q -f --detach "$NEPTUNE_CLIENT_COMMIT"
for patch in "$here"/patches/*.patch; do
    # The generated protocol header has trailing spaces on lines removed by 0003.
    git -C "$src" apply --whitespace=fix "$patch"
done

if [[ ! -x "$work/venv/bin/python3" ]]; then
    python3 -m venv "$work/venv"
fi
"$work/venv/bin/pip" -q install 'mako==1.3.10' 'pyyaml==6.0.3' 'packaging==25.0'
export PATH="$work/venv/bin:$PATH"
cross="$work/cross-mingw.ini"
cat > "$cross.tmp" <<EOF
[binaries]
c = '$LLVM_MINGW/bin/x86_64-w64-mingw32-clang'
cpp = '$LLVM_MINGW/bin/x86_64-w64-mingw32-clang++'
ar = '$LLVM_MINGW/bin/x86_64-w64-mingw32-ar'
strip = '$LLVM_MINGW/bin/x86_64-w64-mingw32-strip'
windres = '$LLVM_MINGW/bin/x86_64-w64-mingw32-windres'
pkg-config = 'false'

[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'

[properties]
needs_exe_wrapper = true
EOF
setup=--reconfigure
if cmp -s "$cross.tmp" "$cross"; then
    rm "$cross.tmp"
else
    mv -f "$cross.tmp" "$cross"
    setup=--wipe
fi
meson setup "$setup" "$client" "$src" --cross-file "$cross" \
    -Dbuildtype=release -Dexpat=disabled -Dgallium-drivers= -Dglx=disabled -Dneptune=true \
    -Dopengl=false -Dplatforms= -Dvulkan-drivers= -Dwrap_mode=nodownload -Dxmlconfig=disabled \
    -Dzlib=disabled -Dzstd=disabled -Dnpt_umd=off
ninja -j "${JOBS:-4}" -C "$client" src/virtio/neptune/d3d11.dll src/virtio/neptune/dxgi.dll \
    src/virtio/neptune/d3d12.dll src/virtio/neptune/nptunix/nptunix.dll

sysroot="$STEAMAC_AARCH64_SYSROOT"
helper="$src/src/virtio/neptune/nptunix"
"$LLVM_MINGW/bin/clang" --target=aarch64-linux-gnu --sysroot="$sysroot" \
    --gcc-toolchain="$sysroot/usr" -fuse-ld="$LLVM_MINGW/bin/ld.lld" \
    -shared -fPIC -O2 -I"$src/include" -I"$sysroot/usr/include/libdrm" \
    "$helper/npt_unix.c" "$helper/npt_unix_wsi.c" "$helper/npt_unix_virtgpu.c" \
    "$helper/npt_display_drm.c" -Wl,-z,defs,-soname,nptunix.so \
    -lxcb -lxcb-dri3 -lxcb-present -ldrm -pthread -ldl -o "$work/nptunix.so"

install -d "$out/x86_64-windows" "$out/aarch64-windows" "$out/aarch64-unix"
for dll in d3d11 dxgi d3d12; do
    install -m 644 "$client/src/virtio/neptune/$dll.dll" "$out/x86_64-windows/$dll.dll"
done
for arch in x86_64 aarch64; do
    install -m 644 "$client/src/virtio/neptune/nptunix/nptunix.dll" "$out/$arch-windows/nptunix.dll"
done
install -m 644 "$work/nptunix.so" "$out/aarch64-unix/nptunix.so"
echo ">> $out"
