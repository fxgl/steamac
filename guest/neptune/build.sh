#!/usr/bin/env bash
# Build the Neptune payload for Proton 11 ARM64 on SteamAC.
# Override the pinned, automatically prepared toolchains with LLVM_MINGW and
# STEAMAC_AARCH64_SYSROOT. With --print-toolchains, only prepare them and print
# shell exports for the optional Dozen or standalone probe builds.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work="$root/work/build/guest-neptune"
src="$work/mesa"
client="$work/client"
out="$root/work/out/neptune-payload"
. "$here/source.env"
. "$here/toolchains.sh"

artifacts() { python3 "$root/scripts/guest-artifacts.py" "$@"; }

case $#:${1:-} in
    0:)
        if [[ -z ${LLVM_MINGW:-} && -z ${STEAMAC_AARCH64_SYSROOT:-} ]] &&
            artifacts check neptune >/dev/null 2>&1; then
            echo ">> guest Neptune: reused verified payload"
            exit 0
        fi
        inputs=$(artifacts begin neptune)
        ;;
    1:--print-toolchains|1:--gptk) ;;
    *) echo "usage: $0 [--print-toolchains|--gptk]" >&2; exit 64 ;;
esac

mingw=$(llvm_mingw)
sysroot=$(aarch64_sysroot)
if [[ ${1:-} == --print-toolchains ]]; then
    printf 'export LLVM_MINGW=%q\nexport STEAMAC_AARCH64_SYSROOT=%q\n' "$mingw" "$sysroot"
    exit 0
fi

for tool in meson ninja; do
    command -v "$tool" >/dev/null || brew install "$tool"
done

if [[ ! -d "$src/.git" ]]; then
    git init -q "$src"
fi
if ! git -C "$src" cat-file -e "$NEPTUNE_CLIENT_COMMIT^{commit}" 2>/dev/null; then
    git -C "$src" fetch -q --depth 1 "$NEPTUNE_CLIENT_REPO" "$NEPTUNE_CLIENT_COMMIT"
fi
if [[ ! -x "$work/venv/bin/python3" ]]; then
    python3 -m venv "$work/venv"
fi
"$work/venv/bin/pip" -q install 'mako==1.3.10' 'pyyaml==6.0.3' 'packaging==25.0'
export PATH="$work/venv/bin:$PATH"

write_cross() {
    local cc=$mingw/bin/$1-w64-mingw32
    cat > "$3" <<EOF
[binaries]
c = '$cc-clang'
cpp = '$cc-clang++'
ar = '$cc-ar'
strip = '$cc-strip'
windres = '$cc-windres'
pkg-config = 'false'

[host_machine]
system = 'windows'
cpu_family = '$2'
cpu = '$1'
endian = 'little'

[properties]
needs_exe_wrapper = true
EOF
}

build_unix() {
    local helper=$1/src/virtio/neptune/nptunix
    "$mingw/bin/clang" --target=aarch64-linux-gnu --sysroot="$sysroot" \
        --gcc-toolchain="$sysroot/usr" -fuse-ld="$mingw/bin/ld.lld" \
        -shared -fPIC -O2 -I"$1/include" -I"$sysroot/usr/include/libdrm" \
        "$helper/npt_unix.c" "$helper/npt_unix_wsi.c" "$helper/npt_unix_virtgpu.c" \
        "$helper/npt_display_drm.c" -Wl,-z,defs,-soname,nptunix.so \
        -lxcb -lxcb-dri3 -lxcb-present -ldrm -pthread -ldl -o "$2"
}

if [[ ${1:-} == --gptk ]]; then
    # The dual-architecture tool stays outside the packaged guest layer.
    . "$here/dozen/build.sh"
    exit 0
fi

git -C "$src" checkout -q -f --detach "$NEPTUNE_CLIENT_COMMIT"
for patch in "$here"/patches/*.patch; do
    # The generated protocol header has trailing spaces on lines removed by 0003.
    git -C "$src" apply --whitespace=fix "$patch"
done

cross="$work/cross-mingw.ini"
write_cross x86_64 x86_64 "$cross.tmp"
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

build_unix "$src" "$work/nptunix.so"
install -d "$out/x86_64-windows" "$out/aarch64-windows" "$out/aarch64-unix"
for dll in d3d11 dxgi d3d12; do
    install -m 644 "$client/src/virtio/neptune/$dll.dll" "$out/x86_64-windows/$dll.dll"
done
for arch in x86_64 aarch64; do
    install -m 644 "$client/src/virtio/neptune/nptunix/nptunix.dll" "$out/$arch-windows/nptunix.dll"
done
install -m 644 "$work/nptunix.so" "$out/aarch64-unix/nptunix.so"
artifacts finish neptune "$inputs"
echo ">> $out"
