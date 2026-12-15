#!/usr/bin/env bash
# Build the optional Windows Vulkan path after ./build.sh d3dmetal.
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${LLVM_MINGW:?set LLVM_MINGW as for the Neptune client}"
: "${STEAMAC_AARCH64_SYSROOT:?set STEAMAC_AARCH64_SYSROOT as for the Neptune client}"
: "${DXIL_DLL:?set DXIL_DLL to the x64 dxil.dll}"
: "${DXIL_X86:?set DXIL_X86 to the x86 dxil.dll}"
. guest/neptune/source.env
n=${NEPTUNE_BUILD:-work/build/guest-neptune}
if [[ ! -d "$n/mesa/.git" || ! -f "$n/cross-mingw.ini" ]]; then
    echo 'Build the Neptune client first with ./build.sh d3dmetal' >&2
    exit 1
fi
n=$(cd "$n" && pwd)
for file in "$DXIL_DLL" "$DXIL_X86"; do
    [[ -f "$file" ]] || { echo "Missing DXIL validator: $file" >&2; exit 1; }
done
export PATH="$n/venv/bin:$PATH"
jobs=${JOBS:-4}
cache=$PWD/work/dozen
mkdir -p "$cache"
checkout() {
    local dir=$cache/$1
    if [[ ! -d "$dir/.git" ]]; then
        git clone --depth 1 --branch "$3" "https://github.com/$2.git" "$dir"
    fi
    [[ $(git -C "$dir" rev-parse HEAD) == "$(git -C "$dir" rev-parse "$3^{commit}")" ]] ||
        { echo "Expected $3 in $dir" >&2; exit 1; }
}
checkout headers KhronosGroup/Vulkan-Headers v1.4.328
checkout loader KhronosGroup/Vulkan-Loader v1.4.328
checkout directx-headers microsoft/DirectX-Headers v1.618.1
checkout dxvk doitsujin/dxvk v1.10.3
checkout catch2 catchorg/Catch2 v3.16.1

# Keep both the pinned Neptune checkout and its normal x64 build untouched.
w=$(mktemp -d work/dozen.XXXXXXXX)
out=$PWD/$w/payload
mkdir -p "$w/mesa" "$w/dxvk" "$out/aarch64-unix"
git -C "$n/mesa" archive "$NEPTUNE_CLIENT_COMMIT" | tar -xf - -C "$w/mesa"
git -C "$cache/dxvk" archive v1.10.3 | tar -xf - -C "$w/dxvk"
for patch in guest/neptune/patches/*.patch guest/neptune/dozen/patches/*.patch; do
    git apply --whitespace=fix --directory="$w/mesa" "$patch"
done
git apply --directory="$w/dxvk" guest/neptune/dozen/dxvk/patches/*.patch
headers=$w/mesa/subprojects/DirectX-Headers-1.0
mkdir "$headers"
git -C "$cache/directx-headers" archive v1.618.1 | tar -xf - -C "$headers"
cmake -G Ninja -S "$cache/headers" -B "$cache/headers-config" -DCMAKE_INSTALL_PREFIX="$cache/headers-install"
cmake --install "$cache/headers-config"

tests=tests/graphics/dozen
git -C "$cache/catch2" archive v3.16.1 extras/catch_amalgamated.{cpp,hpp} | tar -xf - -C "$w"
for variant in UNORM UINT USCALED BONES SSCALED; do
    glslangValidator -V --quiet --target-env vulkan1.2 -D"$variant" --vn "${variant}_vert" \
        "$tests/scaled_vertex_fetch.vert" -o "$w/scaled_vertex_fetch_$variant.h"
done
glslangValidator -V --quiet --target-env vulkan1.2 --vn colour_frag \
    "$tests/scaled_vertex_fetch.frag" -o "$w/scaled_vertex_fetch_frag.h"

sysroot=$STEAMAC_AARCH64_SYSROOT
helper=$w/mesa/src/virtio/neptune/nptunix
"$LLVM_MINGW/bin/clang" --target=aarch64-linux-gnu --sysroot="$sysroot" \
    --gcc-toolchain="$sysroot/usr" -fuse-ld="$LLVM_MINGW/bin/ld.lld" \
    -shared -fPIC -O2 -I"$w/mesa/include" -I"$sysroot/usr/include/libdrm" \
    "$helper"/{npt_unix,npt_unix_wsi,npt_unix_virtgpu,npt_display_drm}.c \
    -Wl,-z,defs,-soname,nptunix.so -lxcb -lxcb-dri3 -lxcb-present -ldrm -pthread -ldl -o "$out/aarch64-unix/nptunix.so"

build_windows() {
    local arch=$1 cpu=$2 family=$3 dxil=$4
    local build=$w/$arch dest=$out/$arch-windows cc=$LLVM_MINGW/bin/$cpu-w64-mingw32
    local p=src/virtio/neptune icd=src/microsoft/vulkan/vulkan_dzn.dll
    mkdir "$build" "$dest"
    sed -e "s/x86_64-w64/$cpu-w64/g" -e "s/cpu_family = 'x86_64'/cpu_family = '$family'/" \
        -e "s/cpu = 'x86_64'/cpu = '$cpu'/" "$n/cross-mingw.ini" > "$build/cross.ini"
    meson setup "$build/mesa" "$w/mesa" --cross-file "$build/cross.ini" -Dbuildtype=release \
        -Dplatforms=windows -Dvulkan-drivers=microsoft-experimental -Dgallium-drivers= \
        -Degl=disabled -Dgbm=disabled -Dglx=disabled -Dopengl=false -Dneptune=true \
        -Dnpt_umd=off -Dllvm=disabled -Dexpat=disabled -Dxmlconfig=disabled -Dzlib=disabled -Dzstd=disabled
    ninja -j "$jobs" -C "$build/mesa" "$p"/{dxgi.dll,d3d11.dll,d3d12.dll,nptunix/nptunix.dll} "$icd"
    cp "$build/mesa/$p"/{dxgi.dll,d3d11.dll,d3d12.dll,nptunix/nptunix.dll} "$build/mesa/$icd" "$dest/"
    meson setup "$build/dxvk" "$w/dxvk" --cross-file "$build/cross.ini" -Dbuildtype=release
    ninja -j "$jobs" -C "$build/dxvk" src/d3d9/d3d9.dll
    cp "$build/dxvk/src/d3d9/d3d9.dll" "$dest/"
    cmake -G Ninja -S "$cache/loader" -B "$build/loader" -DCMAKE_SYSTEM_NAME=Windows \
        -DCMAKE_SYSTEM_PROCESSOR="$cpu" -DCMAKE_C_COMPILER="$cc-clang" -DCMAKE_RC_COMPILER="$cc-windres" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$cache/headers-install" -DBUILD_TESTS=OFF -DUSE_GAS=ON
    cmake --build "$build/loader" --target vulkan --parallel "$jobs"
    "$cc-clang" -Wall -Wextra -Werror scripts/test/neptune-dozen.c -I "$cache/headers-install/include" \
        -L "$build/loader/loader" -lvulkan-1 -o "$dest/probe.exe"
    "$cc-clang++" -std=c++20 -Wall -Wextra -Werror -O1 -static -s -Wl,--gc-sections \
        -I "$w" -isystem "$w/extras" -isystem "$cache/headers-install/include" \
        "$tests"/*.cpp "$w/extras/catch_amalgamated.cpp" "$build/loader/loader/libvulkan-1.dll.a" \
        -o "$dest/graphics-tests.exe"
    cp "$build/loader/loader/vulkan-1.dll" "$dest/"
    cp "$dxil" "$dest/DXIL.dll"
    cp guest/neptune/dozen/dzn_icd.json "$dest/"
}
build_windows i386 i686 x86 "$DXIL_X86"
build_windows x86_64 x86_64 x86_64 "$DXIL_DLL"
cp guest/neptune/dozen/register.bat "$out/"
"$LLVM_MINGW/bin/i686-w64-mingw32-clang" scripts/test/neptune-d3d9.c -ld3d9 -o "$out/d3d9.exe"
"$LLVM_MINGW/bin/x86_64-w64-mingw32-clang" scripts/test/neptune-d3d11.c -ld3d11 -o "$out/d3d11.exe"
"$LLVM_MINGW/bin/x86_64-w64-mingw32-clang" scripts/test/neptune-d3d12.c -ld3d12 -o "$out/d3d12.exe"
echo "$out"
