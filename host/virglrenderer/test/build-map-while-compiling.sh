#!/bin/sh
# Cross-build map_while_compiling.c for the arm64 SteamOS guest, with a shader that takes the host
# about 0.1 s to translate.
#   host/virglrenderer/test/build-map-while-compiling.sh   ->  work/build/map-while-compiling/{map_while_compiling,comp.spv}
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=$root/work/build/map-while-compiling
mkdir -p "$out"
cp "$here/map_while_compiling.c" "$out/"
python3 "$root/host/moltenvk/repro/shaders/pipeline_translate/generate.py" comp > "$out/large.comp"
glslangValidator -V --quiet -S comp "$out/large.comp" -o "$out/comp.spv"
docker run --rm --platform linux/arm64 -v "$out:/w" -w /w debian:bookworm sh -c '
    set -eu
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
        gcc libc6-dev libvulkan-dev > /dev/null
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror -pthread -o map_while_compiling map_while_compiling.c -lvulkan
'
echo ">> $out/map_while_compiling"
