#!/bin/sh
# Runs in the Proton SDK container (see build.sh): Wine's unix ntdll.so, first from the unpatched
# tree to prove that this build reproduces Valve's file, then with /steamac/patches applied.
# The tree sits where Proton's own build puts it (build-dir/src-wine and obj-wine-aarch64) and is
# configured with Proton's flags: paths and flags both end up in the binary.
set -eu
B=/builds/proton/proton/build-dir
src=$B/src-wine
obj=$B/obj-wine-aarch64

if [ "$(cat "$B/.commit" 2> /dev/null)" != "$WINE_COMMIT" ]; then
    rm -rf "$src" "$obj"
    mkdir -p "$src"
    tar -C /src/wine --exclude=.git -cf - . | tar -C "$src" -xf -
    cd "$src"
    # generated files that Valve's source tarball has and the git tree lacks
    tools/make_requests
    tools/make_specfiles
    XDG_CACHE_HOME=$B/cache dlls/winevulkan/make_vulkan > /dev/null
    autoreconf -fi
    echo "$WINE_COMMIT" > "$B/.commit"
fi

mkdir -p "$obj"
cd "$obj"
if [ ! -f Makefile ]; then
    flags="-Wno-discarded-qualifiers -march=armv8.2-a -mtune=cortex-x3 -O2 -fwrapv -fno-strict-aliasing -ggdb -ffunction-sections -fdata-sections -fno-omit-frame-pointer -ffile-prefix-map=$src=."
    echo ">> configure"
    env CC=aarch64-linux-gnu-gcc CXX=aarch64-linux-gnu-g++ CFLAGS="$flags" CPPFLAGS="$flags" CXXFLAGS="-std=c++17 $flags" \
        ../src-wine/configure -C -q --prefix=$B/dst-wine-aarch64 --libdir=$B/dst-wine-aarch64/lib \
        --host=aarch64-linux-gnu --enable-werror --with-mingw=clang --disable-tests \
        --enable-archs=arm64ec,aarch64,i386,x86_64 > configure.log 2>&1 || { tail -n 40 configure.log; exit 1; }
fi

patched_files=$(sed -n 's|^+++ b/||p' /steamac/patches/*.patch | sort -u)
make_ntdll() { # output name
    # To a file: a filter that stops reading would kill make half way.
    make -j"$(nproc)" dlls/ntdll/ntdll.so > make.log 2>&1 || { tail -n 40 make.log; exit 1; }
    llvm-objcopy --strip-debug dlls/ntdll/ntdll.so "/out/$1"
}

echo ">> ntdll.so, unpatched"
# Also the files an earlier run patched: a patch edited since may no longer name them.
restored=$src/.steamac-patched
for f in $(cat "$restored" 2> /dev/null) $patched_files; do cp "/src/wine/$f" "$src/$f"; done
printf '%s\n' $patched_files > "$restored"
make_ntdll ntdll-stock.so
seen=$(sha256sum /out/ntdll-stock.so | cut -d' ' -f1)
if [ "$seen" != "$STOCK_SHA256" ]; then
    echo "the unpatched build is not Valve's ntdll.so: expected sha256 $STOCK_SHA256, built $seen" >&2
    echo "(another Proton build, SDK image or set of flags; the patched file would not be trusted either)" >&2
    exit 1
fi

for p in /steamac/patches/*.patch; do
    echo ">> applying $(basename "$p")"
    patch -d "$src" -p1 -F0 --no-backup-if-mismatch < "$p"
done
echo ">> ntdll.so, patched"
make_ntdll ntdll.so
chown "$OWNER" /out/ntdll.so /out/ntdll-stock.so
