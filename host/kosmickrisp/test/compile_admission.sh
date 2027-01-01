#!/bin/sh
# Run against the Mesa source after applying the FX series.
set -eu
src=${1:?pass the patched Mesa source directory}/src
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Keep the actual entry point under test, with Metal and the scheduler stubbed.
sed -n '/^kk_compile_enqueue(struct kk_device /,/^}/p' \
    "$src/kosmickrisp/vulkan/kk_shader.c" > "$tmp/enqueue.inc"
test -s "$tmp/enqueue.inc"
sed '1s/^/static void /' "$tmp/enqueue.inc" > "$tmp/function"
mv "$tmp/function" "$tmp/enqueue.inc"
${CC:-cc} -std=c11 -pthread -I"$tmp" -I"$src" ${CFLAGS:-} \
    "$here/compile_admission.c" -o "$tmp/test"
"$tmp/test"
