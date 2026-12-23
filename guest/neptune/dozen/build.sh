# Sourced by guest/neptune/build.sh --gptk after the shared toolchain setup.
cd "$root"
: "${DXIL_DLL:?set DXIL_DLL to the x64 dxil.dll}"
: "${DXIL_X86:?set DXIL_X86 to the x86 dxil.dll}"

# Both validators are named DXIL.dll. Catch swapped downloads before compiling Mesa.
check_dxil() {
    local file=$1 arch=$2
    if ! "$mingw/bin/llvm-readobj" --coff-exports "$file" | awk -v arch="$arch" '
        $1 == "Format:" && $2 == "COFF-" arch { correct_arch = 1 }
        $1 == "Name:" && $2 == "DxcCreateInstance" { factory = 1 }
        END { exit !(correct_arch && factory) }
    '; then
        echo "Expected a $arch DXIL validator exporting DxcCreateInstance at $file" >&2
        exit 1
    fi
}
check_dxil "$DXIL_DLL" x86-64
check_dxil "$DXIL_X86" i386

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

# Patch only throwaway source trees. Publish the payload after both builds pass.
w=$(mktemp -d work/gptk-build.XXXXXXXX)
trap 'rm -rf "$w"' EXIT
out=$PWD/$w/payload
mkdir -p "$w/mesa" "$w/dxvk" "$w/loader" "$out/aarch64-unix"
git -C "$src" archive "$NEPTUNE_CLIENT_COMMIT" | tar -xf - -C "$w/mesa"
git -C "$cache/dxvk" archive v1.10.3 | tar -xf - -C "$w/dxvk"
git -C "$cache/loader" archive v1.4.328 | tar -xf - -C "$w/loader"
for patch in guest/neptune/patches/*.patch guest/neptune/dozen/patches/*.patch; do
    git apply --whitespace=fix --directory="$w/mesa" "$patch"
done
git apply --directory="$w/dxvk" guest/neptune/dozen/dxvk/patches/*.patch
git apply --directory="$w/loader" guest/neptune/dozen/loader/patches/*.patch
# The import library takes its module name from LIBRARY in DXVK's .def files.
for api in dxgi d3d11; do
    def="$w/dxvk/src/$api/$api.def"
    sed "1s/^LIBRARY .*/LIBRARY gptk-$api.dll/" "$def" > "$def.new"
    mv "$def.new" "$def"
done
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

build_unix "$w/mesa" "$out/aarch64-unix/nptunix.so"

# Games import three Windows module names. Use their existing export lists
# for both the common client and loader-resolved forwards, including ordinals.
p=src/virtio/neptune
defs=$w/mesa/$p
echo EXPORTS > "$defs/steamac-gptk.def"
for api in dxgi d3d11 d3d12; do
    sed '1,2d' "$defs/$api.def" >> "$defs/steamac-gptk.def"
    awk 'BEGIN {print "EXPORTS"} /^[[:space:]]+[A-Za-z]/ {
        print $1 "=steamac-gptk." $1, ($NF ~ /^@/ ? $NF : "")
    }' "$defs/$api.def" > "$w/$api.def"
done

build_windows() {
    local arch=$1 cpu=$2 family=$3 dxil=$4
    local build=$w/$arch dest=$out/$arch-windows cc=$mingw/bin/$cpu-w64-mingw32
    local icd=src/microsoft/vulkan/vulkan_dzn.dll
    mkdir "$build" "$dest"
    write_cross "$cpu" "$family" "$build/cross.ini"
    meson setup "$build/mesa" "$w/mesa" --cross-file "$build/cross.ini" -Dbuildtype=release \
        -Dplatforms=windows -Dvulkan-drivers=microsoft-experimental -Dgallium-drivers= \
        -Degl=disabled -Dgbm=disabled -Dglx=disabled -Dopengl=false -Dneptune=true \
        -Dnpt_umd=off -Dllvm=disabled -Dexpat=disabled -Dxmlconfig=disabled -Dzlib=disabled -Dzstd=disabled
    ninja -j "$jobs" -C "$build/mesa" "$p"/{steamac-gptk.dll,nptunix/nptunix.dll} "$icd"
    cp "$build/mesa/$p"/{steamac-gptk.dll,nptunix/nptunix.dll} "$build/mesa/$icd" "$dest/"
    "$cc-clang" -c -x c /dev/null -o "$build/empty.obj"
    for api in dxgi d3d11 d3d12; do
        "$mingw/bin/lld-link" -dll -noentry -noimplib -def:"$w/$api.def" \
            -out:"$dest/$api.dll" "$build/empty.obj"
    done
    meson setup "$build/dxvk" "$w/dxvk" --cross-file "$build/cross.ini" -Dbuildtype=release
    ninja -j "$jobs" -C "$build/dxvk" src/d3d9/d3d9.dll src/d3d10/{d3d10,d3d10_1}.dll
    cp "$build/dxvk/src/"{d3d9/d3d9,d3d10/d3d10,d3d10/d3d10_1,d3d10/d3d10core,d3d11/gptk-d3d11,dxgi/gptk-dxgi}.dll "$dest/"
    cmake -G Ninja -S "$w/loader" -B "$build/loader" -DCMAKE_SYSTEM_NAME=Windows \
        -DCMAKE_SYSTEM_PROCESSOR="$cpu" -DCMAKE_C_COMPILER="$cc-clang" -DCMAKE_RC_COMPILER="$cc-windres" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$cache/headers-install" -DBUILD_TESTS=OFF -DUSE_GAS=ON
    cmake --build "$build/loader" --target vulkan --parallel "$jobs"
    "$cc-clang" -Wall -Wextra -Werror scripts/test/neptune-dozen.c -I "$cache/headers-install/include" \
        -L "$build/loader/loader" -lvulkan-1 -o "$dest/probe.exe"
    "$cc-clang++" -std=c++20 -Wall -Wextra -Werror -O1 -static -s -Wl,--gc-sections \
        -I "$w" -isystem "$w/extras" -isystem "$cache/headers-install/include" \
        "$tests"/*.cpp "$w/extras/catch_amalgamated.cpp" "$build/loader/loader/libvulkan-1.dll.a" \
        -o "$dest/graphics-tests.exe"
    "$cc-clang" -Wall -Wextra -Werror scripts/test/neptune-d3d9.c -ld3d9 -o "$dest/d3d9.exe"
    "$cc-clang" -Wall -Wextra -Werror scripts/test/neptune-d3d11.c -ld3d11 -o "$dest/d3d11.exe"
    cp "$build/loader/loader/vulkan-1.dll" "$dest/"
    cp "$dxil" "$dest/DXIL.dll"
    cp guest/neptune/dozen/dzn_icd.json "$dest/"
}
build_windows i386 i686 x86 "$DXIL_X86"
build_windows x86_64 x86_64 x86_64 "$DXIL_DLL"
cp guest/neptune/dozen/register.bat "$out/"
"$mingw/bin/x86_64-w64-mingw32-clang" scripts/test/neptune-d3d10.c -ld3d10 "$w/x86_64/dxvk/src/d3d10/d3d10_1.dll.a" -o "$out/d3d10.exe"
"$mingw/bin/x86_64-w64-mingw32-clang" scripts/test/neptune-d3d12.c -ld3d12 -o "$out/d3d12.exe"
"$mingw/bin/x86_64-w64-mingw32-clang++" -std=c++17 -Wall -Wextra -Werror -static -s \
    tests/graphics/neptune/bgra_present.cpp -ld3d12 -ldxgi -o "$out/bgra-present.exe"
mkdir -p work/out
if [[ -L work/out/gptk ]]; then
    echo "Refusing to replace symlink work/out/gptk" >&2
    exit 1
fi
if [[ -d work/out/gptk ]]; then
    mv work/out/gptk "$w/previous"
fi
if ! mv "$out" work/out/gptk; then
    [[ ! -d "$w/previous" ]] || mv "$w/previous" work/out/gptk
    exit 1
fi
echo ">> $PWD/work/out/gptk"
