#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export VK_DRIVER_FILES=${1:?pass the KosmicKrisp ICD JSON path}
unset VK_ICD_FILENAMES
export MESA_SHADER_CACHE_DISABLE=true MESA_KK_DEBUG=msl MESA_KK_ASYNC_DISPATCHES=0
unset KK_TEST_REJECT KK_TEST_RECORD
inc=$root/work/build/host-moltenvk/src/Package/Release/MoltenVK/include
loader=$(brew --prefix vulkan-loader)/lib
xcrun clang -Wall -Werror -I"$inc" "$root/host/moltenvk/repro/sentry_57_shared.c" \
    -L"$loader" -lvulkan "-Wl,-rpath,$loader" -o "$work/test"
for pairs in 4095 4096 4097 4128 4217 8192; do
    glslangValidator -V --target-env vulkan1.3 -DPAIRS="$pairs" "$here/shared_tail.comp" -o "$work/test.spv"
    spirv-val --target-env vulkan1.3 "$work/test.spv"
    "$work/test" --tail "$work/test.spv" 2>"$work/msl" || { tail -12 "$work/msl"; exit 1; }
    if [ "$pairs" -le 4096 ]; then
        if grep -q 'kk: shared tail' "$work/msl"; then exit 1; fi
    else
        stride=$(( ((pairs * 8 - 32768 + 15) / 16) * 16 ))
        grep -F "kk: shared tail $stride bytes per workgroup" "$work/msl"
        grep -q 'threadgroup_barrier(.*mem_device' "$work/msl"
    fi
done
# PAIRS=8192: each workgroup needs exactly 32 KiB of extra storage.
for mode in base limit secondary; do
    KK_TEST_RECORD=$mode "$work/test" --tail "$work/test.spv" 2>"$work/msl" ||
        { tail -12 "$work/msl"; exit 1; }
done
check_pack() {
    before=$1 after=$2 tail=$3
    shift 3
    glslangValidator -V --target-env vulkan1.3 "$@" "$here/shared_pack.comp" -o "$work/test.spv"
    spirv-val --target-env vulkan1.3 "$work/test.spv"
    "$work/test" --tail "$work/test.spv" 2>"$work/msl" || { tail -12 "$work/msl"; exit 1; }
    if [ "$before" = "$after" ]; then
        if grep -q 'kk: packed shared arrays' "$work/msl"; then exit 1; fi
    else
        grep -F "kk: packed shared arrays $before -> $after" "$work/msl"
    fi
    if [ "$tail" -eq 0 ]; then
        if grep -q 'kk: shared tail' "$work/msl"; then exit 1; fi
        grep -Fq "threadgroup char shared_data[$after];" "$work/msl"
    else
        grep -F "kk: shared tail $tail bytes per workgroup" "$work/msl"
    fi
}
check_pack 48000 24000 0 -DSIZE=3000
check_pack 72000 968 0 -DSIZE=9000 -DPREFIX
check_pack 80000 40000 7232 -DSIZE=5000
check_pack 48000 48000 15232 -DSIZE=3000 -DOVERLAP
check_pack 48000 48000 15232 -DSIZE=3000 -DFENCE_ONLY
for mode in simultaneous indirect budget; do
    KK_TEST_REJECT=$mode "$work/test" --tail "$work/test.spv" 2>"$work/msl" ||
        { tail -12 "$work/msl"; exit 1; }
done
for flags in '-DPAIRS=4128 -DSHARED_ATOMIC=1' '-DPAIRS=8193'; do
    glslangValidator -V --target-env vulkan1.3 $flags "$here/shared_tail.comp" -o "$work/test.spv"
    spirv-val --target-env vulkan1.3 "$work/test.spv"
    KK_TEST_REJECT=shader "$work/test" --tail "$work/test.spv" 2>"$work/msl" ||
        { tail -12 "$work/msl"; exit 1; }
    if grep -Eq 'shared tail|Failed to create MTL|XPC_ERROR' "$work/msl"; then exit 1; fi
done
