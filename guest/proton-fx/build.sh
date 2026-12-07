#!/usr/bin/env bash
# Builds Wine's unix ntdll.so for Proton Experimental (ARM64) from Valve's pinned Wine commit plus
# patches/, for the proton-fx tool beside this script:
#   0001 ntdll: a pool for anonymous semaphore handles that were closed unused. Unity creates and
#        closes thousands a second and each create and close is a wineserver round trip
#        (Schedule I: 8,744 of about 10,000 requests a second). WINE_SEM_POOL=0 turns it off.
# The container first builds the unpatched tree and stops unless the result is Valve's shipped
# ntdll.so byte for byte (same SDK image, paths and flags as Proton's own build): the patched
# file then differs from the shipped one by the patches alone. ntdll.so.json records that stock
# hash, and proton-fx replaces only an ntdll.so with exactly that hash: after a Proton update it
# leaves ntdll.so stock until the pins below follow the new build.
# Output: work/out/proton-fx/{proton-fx,prebuilt/ntdll.so,prebuilt/ntdll.so.json,PROTON-FX.txt}.
# Not part of ./build.sh and not installed into the layer: copy the directory into the guest and
# run "proton-fx build" there (see the tool's header). Needs Docker (linux/arm64) and the
# network (the SDK image; Wine's make_vulkan downloads the Vulkan registry).
# Usage: guest/proton-fx/build.sh [clean]
set -euo pipefail

# "version" of steamapps/common/Proton Experimental (ARM64): 1796320562 experimental-11.0-20261203b-arm64
WINE_URL=https://github.com/ValveSoftware/wine.git
# the wine submodule of ValveSoftware/Proton 9b2d233cff80aa4070bcd0b75eb784bee7d691e4
WINE_COMMIT=9e1b158b072aa45e46e316b60cfac44dedeaed3b
# files/lib/wine/aarch64-unix/ntdll.so of that Proton build
STOCK_SHA256=f1d7c8159642cd6a48793bb775a1fbc0b1648934747622bc0674458b823c8aa4
# registry.gitlab.steamos.cloud/proton/steamrt4/sdk/arm64-llvm:4.0.20260714.251823-0
IMAGE=registry.gitlab.steamos.cloud/proton/steamrt4/sdk/arm64-llvm@sha256:3a8199ffdd54c51f47e1b0d059e6fe583745214043f1f8c2e2e18377e72a3776
VOLUME=steamac-proton-fx-build

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=$REPO/work/build/guest-proton-fx
OUT=$REPO/work/out/proton-fx

if [ "${1:-}" = clean ]; then
    rm -rf "$WORK" "$OUT"
    docker volume rm -f "$VOLUME" > /dev/null
    exit 0
fi
mkdir -p "$WORK/out"

src=$WORK/src
if [ ! -d "$src/.git" ]; then
    git init -q "$src"
    git -C "$src" remote add origin "$WINE_URL"
fi
git -C "$src" cat-file -e "$WINE_COMMIT^{commit}" 2> /dev/null ||
    git -C "$src" fetch -q --depth 1 origin "$WINE_COMMIT"
git -C "$src" checkout -q -f --detach "$WINE_COMMIT"
git -C "$src" clean -q -fdx
patch_rev=$(cat "$HERE"/patches/*.patch | shasum -a 256 | cut -c1-8)

# The build tree lives in a volume: Proton's absolute build paths, and a case-sensitive filesystem.
docker volume create "$VOLUME" > /dev/null
docker run --rm --platform linux/arm64 \
    -e WINE_COMMIT="$WINE_COMMIT" -e STOCK_SHA256="$STOCK_SHA256" -e OWNER="$(id -u):$(id -g)" \
    -v "$VOLUME:/builds/proton/proton/build-dir" -v "$src:/src/wine:ro" \
    -v "$HERE:/steamac:ro" -v "$WORK/out:/out" "$IMAGE" sh /steamac/container-build.sh

built=$WORK/out/ntdll.so
file -b "$built" | grep -q 'ARM aarch64' || { echo "ntdll.so is not an aarch64 library" >&2; exit 1; }
sha=$(shasum -a 256 "$built" | cut -d' ' -f1)

rm -rf "$OUT.new"
install -d "$OUT.new/prebuilt"
install -m 0755 "$HERE/proton-fx" "$OUT.new/proton-fx"
install -m 0755 "$built" "$OUT.new/prebuilt/ntdll.so"
cat > "$OUT.new/prebuilt/ntdll.so.json" << EOF
{
  "file": "files/lib/wine/aarch64-unix/ntdll.so",
  "what": "semaphore handle pool in ntdll.so (guest/proton-fx/patches, revision $patch_rev, on ValveSoftware/wine ${WINE_COMMIT:0:8})",
  "for_stock_sha256": "$STOCK_SHA256",
  "sha256": "$sha"
}
EOF
{
    echo "Wine $WINE_COMMIT ($WINE_URL)"
    echo "patch revision: $patch_rev"
    for p in "$HERE"/patches/*.patch; do echo "  $(basename "$p")"; done
    echo "built in $IMAGE (linux/arm64)"
    echo "replaces only an ntdll.so with sha256 $STOCK_SHA256"
} > "$OUT.new/PROTON-FX.txt"
rm -rf "$OUT"
mv "$OUT.new" "$OUT"
echo ">> $OUT/prebuilt/ntdll.so ($sha)"
