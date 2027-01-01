#!/bin/sh
# STEAMAC-2M (Drunken Goddess Reflux): the vertex shader writes float4 where the fragment shader
# reads uint, or nothing at all. Metal refused the pipeline ("Fragment input(s) `user(locn3)`
# mismatching vertex shader output type(s) or not written by vertex shader") and its draws were
# missing. Every pixel and the pipeline cache are checked, see stage_widths.c.
# Usage: sh host/moltenvk/repro/sentry-2m-link.sh <absolute-libdir> [absolute-output-dir]
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../.." && pwd)
libdir=${1:?usage: sentry-2m-link.sh absolute-libdir [absolute-output-dir]}
work=${2:-$root/work/scratch/sentry-2m-link}
inc=${VULKAN_INCLUDE:-$root/work/build/host-moltenvk/src/Package/Release/MoltenVK/include}
mkdir -p "$work/spv"

for producer in 0 1 2; do
    glslangValidator -V --quiet --target-env vulkan1.3 -DPRODUCER="$producer" \
        "$here/shaders/link_types/link.vert" -o "$work/spv/p$producer-t3-m0-c0.vert.spv"
    for consumer in 0 1 2 3 4 5 6 7; do
        glslangValidator -V --quiet --target-env vulkan1.3 -DPRODUCER="$producer" -DCONSUMER="$consumer" \
            "$here/shaders/link_types/link.frag" -o "$work/spv/p$producer-q$consumer-t3-m0-c0.frag.spv"
    done
done
xcrun clang -std=c11 -Wall -Werror -O1 -I"$inc" "$here/stage_widths.c" \
    -L"$libdir" -lMoltenVK -Wl,-rpath,"$libdir" -o "$work/stage_widths"
export MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=assert MVK_CONFIG_LOG_LEVEL=1
"$work/stage_widths" "$work/spv" --link-types
