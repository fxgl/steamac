#!/bin/sh
# Build the Intel adapter without any Apple toolkit files. At runtime,
# D3DMETAL_FRAMEWORK_PATH points to the user's toolkit and
# NPT_D3D12_LIBRARY_PATH points to this dylib.
set -eu
export MACOSX_DEPLOYMENT_TARGET=15.0

# The Neptune pin in guest/neptune/source.env uses this adapter ABI.
commit=af1ee1710711fadff41dead87960d0f1336c1047
sha256=8c654f11cd4b8699e5dbf6bafe3ef621a59e7113fc398c60af82093bc529a36f

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/work/build/host-neptune-d3dmetal
src=$work/src
build=$work/build
out=$root/work/out/host/lib
archive=$work/$commit.tar.gz

inputs=$(python3 "$root/scripts/guest-artifacts.py" begin d3dmetal-adapter)
mkdir -p "$work" "$out"
if [ ! -f "$archive" ]; then
    curl -fsSL --retry 3 -o "$archive.tmp" "https://github.com/utmapp/d3dmetal-native/archive/$commit.tar.gz"
    mv -f "$archive.tmp" "$archive"
fi
echo "$sha256  $archive" | shasum -a 256 -c -
rm -rf "$src" "$build"
mkdir -p "$src"
tar -xf "$archive" -C "$src" --strip-components=1
# Give git apply its own root under Steamac's ignored work directory.
git -C "$src" init -q
for patch in "$here"/d3dmetal-patches/*.patch; do
    git -C "$src" apply --verbose "$patch"
done

meson setup "$build" "$src" --cross-file "$src/build-macos-x86_64.txt" \
    --buildtype=release --force-fallback-for=directx-native -Dtests=disabled
ninja -C "$build"
lib=$build/libd3dmetal-native.dylib
install_name_tool -id @rpath/libd3dmetal-native.dylib "$lib"
codesign --force --sign - "$lib"
mv -f "$lib" "$out/"
python3 "$root/scripts/guest-artifacts.py" finish d3dmetal-adapter "$inputs"
echo ">> $out/libd3dmetal-native.dylib"
