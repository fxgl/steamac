#!/usr/bin/env bash
# Builds Fossilize's replayer for the guest (aarch64) from the pinned commit plus patches/:
#   0001 replay archives merged from several applications at Vulkan 1.3 with every device
#        feature (the first application info decided both, and a Vulkan 1.1 one dropped every
#        SPIR-V 1.6 module of DXVK).
#   0002 skip compute entries known to exceed the replay device's shared memory (STEAMAC-57).
#   0003 leave out device-generated commands: with them Metal crashed the VM on M1 and M2 (STEAMAC-13C).
#   0004 trim unused ImageMSArray declarations in replay copies of sampled-only modules.
# steam-shader-precache (guest/layer) runs it over Steam's pipeline caches while no game runs,
# so KosmicKrisp compiles the Metal programs into the Mac's caches before a game needs them.
# Steam's own steamrtarm64/fossilize_replay (client of 2026-12) cannot: it fails to parse the
# VK_KHR_maintenance8 features DXVK enables (sType 1000574000) and Steam replays only the generic
# shadercache/<appid>/fozpipelinesv6/steam_pipeline_cache.foz, not the per-compat-tool bucket.
# Output: work/out/fossilize/usr/lib/steamac/fossilize-replay + FOSSILIZE.txt (provenance),
# picked up by scripts/steps/30-layer.sh. Needs Docker (linux/arm64: native on Apple silicon);
# Debian 12's glibc and libstdc++ are older than SteamOS's.
# Usage: guest/fossilize/build.sh [clean]
set -euo pipefail

FOSSILIZE_URL=https://github.com/ValveSoftware/Fossilize.git
FOSSILIZE_COMMIT=556da9ff7d7616704dda515756219ab1dab693ec
IMAGE=debian:bookworm@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=$REPO/work/build/guest-fossilize
OUT=$REPO/work/out/fossilize

if [ "${1:-}" = clean ]; then
    rm -rf "$WORK" "$OUT"
    exit 0
fi
inputs=$(python3 "$REPO/scripts/guest-artifacts.py" begin fossilize)
mkdir -p "$WORK"

src=$WORK/src
if [ ! -d "$src/.git" ]; then
    git init -q "$src"
    git -C "$src" remote add origin "$FOSSILIZE_URL"
fi
git -C "$src" cat-file -e "$FOSSILIZE_COMMIT^{commit}" 2> /dev/null ||
    git -C "$src" fetch -q --depth 1 origin "$FOSSILIZE_COMMIT"
git -C "$src" checkout -q -f --detach "$FOSSILIZE_COMMIT"
git -C "$src" clean -q -fdx
git -C "$src" submodule update -q --init --recursive --depth 1
for p in "$HERE"/patches/*.patch; do
    echo ">> applying $(basename "$p")"
    git -C "$src" apply --whitespace=nowarn "$p"
done
patch_rev=$(cat "$HERE"/patches/*.patch | shasum -a 256 | cut -c1-8)

rm -rf "$WORK/build"
docker run --rm --platform linux/arm64 -v "$src:/src:ro" -v "$WORK:/work" "$IMAGE" bash -euo pipefail -c '
    apt-get update -qq > /dev/null
    apt-get install -y -qq --no-install-recommends cmake ninja-build g++ python3 > /dev/null
    cmake -S /src -B /work/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DFOSSILIZE_TESTS=OFF -DFOSSILIZE_REPLAYER_SPIRV_VAL=OFF > /dev/null
    ninja -C /work/build fossilize-replay
    strip /work/build/cli/fossilize-replay
    chown -R '"$(id -u):$(id -g)"' /work/build'

bin=$WORK/build/cli/fossilize-replay
file -b "$bin" | grep -q 'ARM aarch64' || { echo "fossilize-replay is not an aarch64 executable" >&2; exit 1; }

rm -rf "$OUT.new"
install -d "$OUT.new/usr/lib/steamac"
install -m 0755 "$bin" "$OUT.new/usr/lib/steamac/fossilize-replay"
{
    echo "Fossilize $FOSSILIZE_COMMIT ($FOSSILIZE_URL)"
    echo "patch revision: $patch_rev"
    for p in "$HERE"/patches/*.patch; do echo "  $(basename "$p")"; done
    echo "built in $IMAGE (linux/arm64)"
} > "$OUT.new/FOSSILIZE.txt"
rm -rf "$OUT"
mv "$OUT.new" "$OUT"
python3 "$REPO/scripts/guest-artifacts.py" finish fossilize "$inputs"
echo ">> $OUT/usr/lib/steamac/fossilize-replay"
