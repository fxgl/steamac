#!/bin/bash
# On an ARM64 Linux builder, simulate a different installed BusyBox package.
# Reuse the source cache but keep the test image and receipts disposable.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$repo/work/cache" "$tmp/scripts/steps" "$tmp/work/out"
cp "$repo"/scripts/{build-image.sh,config.env,guest-artifacts.py} "$tmp/scripts/"
cp "$repo/scripts/steps/20-initramfs.sh" "$tmp/scripts/steps/"
ln -s "$repo/guest" "$tmp/guest"
ln -s "$repo/work/cache" "$tmp/work/cache"
printf '#!/bin/sh\necho 0:0-test\n' > "$tmp/dpkg-query"
chmod +x "$tmp/dpkg-query"

image=$tmp/work/out/initramfs.cpio.gz
touch "$image.inputs.json"
PATH="$tmp:$PATH" STEAMAC_GUEST_MODE=native "$tmp/scripts/build-image.sh" initramfs
grep -qx '0:0-test' "$image.busybox-version"
[[ -s $image && ! -e $image.inputs.json ]]
