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
    # Track files added by patches so the next forced checkout removes them.
    git -C "$src" apply --index --whitespace=fix "$patch"
done

build_client() {
    local arch=$1 build=$2 bridge=$3
    local cross="$work/cross-$arch.ini" setup=--reconfigure
    write_cross "$arch" "$arch" "$cross.tmp"
    if cmp -s "$cross.tmp" "$cross"; then
        rm "$cross.tmp"
    else
        mv -f "$cross.tmp" "$cross"
        setup=--wipe
    fi
    meson setup "$setup" "$build" "$src" --cross-file "$cross" \
        -Dbuildtype=release -Dexpat=disabled -Dgallium-drivers= -Dglx=disabled -Dneptune=true \
        -Dopengl=false -Dplatforms= -Dvulkan-drivers= -Dwrap_mode=nodownload -Dxmlconfig=disabled \
        -Dzlib=disabled -Dzstd=disabled -Dnpt_umd=off
    ninja -j "${JOBS:-4}" -C "$build" src/virtio/neptune/d3d11.dll src/virtio/neptune/dxgi.dll \
        src/virtio/neptune/d3d12.dll "src/virtio/neptune/nptunix/$bridge.dll"
}
build_client x86_64 "$client" nptunix
build_client aarch64 "$client-aarch64" nptunix-arm64
build_unix "$src" "$work/nptunix.so"

rm -rf "$out"
install -d "$out/x86_64-windows" "$out/aarch64-windows" "$out/aarch64-unix"
install -m 644 "$client/src/virtio/neptune/nptunix/nptunix.dll" "$out/x86_64-windows/"
install -m 644 "$client/src/virtio/neptune/nptunix/nptunix.dll" \
    "$client-aarch64/src/virtio/neptune/nptunix/nptunix-arm64.dll" "$out/aarch64-windows/"
install -m 644 "$work/nptunix.so" "$out/aarch64-unix/nptunix.so"
install -m 644 "$work/nptunix.so" "$out/aarch64-unix/nptunix-arm64.so"

# Proton for ARM64 has one system32 for x86-64 and ARM64 processes, so one file has to serve both. The
# d3d11, dxgi and d3d12 a game loads hold no code: ARM64X images that forward an x86-64 process to
# npt-x64-*.dll and an ARM64 one to npt-arm64-*.dll.
"$mingw/bin/aarch64-w64-mingw32-clang" -c -x c /dev/null -o "$work/empty-arm64.obj"
"$mingw/bin/arm64ec-w64-mingw32-clang" -c -x c /dev/null -o "$work/empty-arm64ec.obj"
for dll in d3d11 dxgi d3d12; do
    install -m 644 "$client/src/virtio/neptune/$dll.dll" "$out/x86_64-windows/npt-x64-$dll.dll"
    install -m 644 "$client-aarch64/src/virtio/neptune/$dll.dll" "$out/aarch64-windows/npt-arm64-$dll.dll"
    for arch in x64 arm64; do
        awk -v target="npt-$arch-$dll" 'BEGIN { print "EXPORTS" } /^[[:space:]]+[A-Za-z]/ {
            print $1 "=" target "." $1, ($NF ~ /^@/ ? $NF : "")
        }' "$src/src/virtio/neptune/$dll.def" > "$work/$dll-$arch.def"
    done
    "$mingw/bin/lld-link" -machine:arm64x -dll -noentry -noimplib -def:"$work/$dll-x64.def" \
        -defarm64native:"$work/$dll-arm64.def" -out:"$out/aarch64-windows/$dll.dll" \
        "$work/empty-arm64.obj" "$work/empty-arm64ec.obj" -include:_load_config_used \
        "$mingw/aarch64-w64-mingw32/lib/"{libmingwex,libmingw32}.a
done
artifacts finish neptune "$inputs"
echo ">> $out"
