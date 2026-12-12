#!/bin/sh
# Usage: sh sentry-57-extra.sh <spirv-cross CLI> <output dir> [--baseline]
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
spvc=${1:?SPIRV-Cross CLI required}
work=${2:?private output directory required}
case ${3:-} in
    '') count=2560; bytes=30720 ;;
    --baseline) count=--reject; bytes=40960 ;;
    *) exit 2 ;;
esac
mkdir -p "$work"
xcrun clang -Wall -Wextra -Werror -fobjc-arc -framework Foundation -framework Metal \
    "$here/sentry-57-extra.m" -o "$work/runtime"
for shape in 0 1 2; do
    glslangValidator -V --target-env vulkan1.3 -DSHAPE="$shape" \
        "$here/sentry-57-extra.comp" -o "$work/shape$shape.spv"
    spirv-val --target-env vulkan1.3 "$work/shape$shape.spv"
    for arrays in template native; do
        set --
        if [ "$arrays" = native ]; then set -- --msl-force-native-arrays; fi
        msl="$work/shape$shape-$arrays.metal"
        "$spvc" "$work/shape$shape.spv" --msl --msl-version 30000 "$@" --output "$msl"
        if [ "$shape" = 2 ]; then
            "$work/runtime" "$msl" 32 512
        else
            "$work/runtime" "$msl" "$count" "$bytes"
        fi
    done
done
