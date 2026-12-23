#!/bin/sh
# Run against the same x86_64 adapter and headers as the Neptune worker.
set -eu
cd "$(dirname "$0")/../.."
: "${D3DMETAL_FRAMEWORK_PATH:?set D3DMETAL_FRAMEWORK_PATH to the local Apple framework}"
case ${1:-} in 11|12) ;; *) echo 'usage: sh scripts/test/shared-bgra.sh 11|12' >&2; exit 2 ;; esac
src=work/build/host-neptune-d3dmetal/src
lib=$PWD/work/out/host/lib
scratch=$(mktemp -d "${TMPDIR:-/tmp}/shared-bgra.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun clang++ -arch x86_64 -std=c++17 -Wall -Wextra -Werror -DWIDL_EXPLICIT_AGGREGATE_RETURNS=1 \
    -I"$src/include" -I"$src/tests" -isystem "$src/include/native/windows" \
    -isystem "$src/include/native/directx" -I"$src/subprojects/directx-native/include" \
    tests/graphics/neptune/shared_bgra.cpp -L"$lib" -ld3dmetal-native -Wl,-rpath,"$lib" -o "$scratch/check"
"$scratch/check" "$1"
