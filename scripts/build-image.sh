#!/bin/bash
# Build the guest disk artifacts for steamac.
#
#   work/out/steamos.img          raw sparse GPT disk  -> guest /dev/vda
#   work/out/initramfs.cpio.gz    boot stage (busybox + guest/initramfs/init)
#   work/out/steamac-layer.img    read-only erofs /usr layer -> guest /dev/vdb
#                                 (includes guest/progress-agent, built in Rust)
#
# The Docker path is the default.
# All loop/mkfs/btrfs work runs in a privileged linux/arm64 OrbStack container
# built from docker/steamac.disk-builder.Dockerfile (pinned). Idempotent: the verified
# rootfs reconstruction is cached in work/cache/, everything else is rebuilt.
#
# Usage: scripts/build-image.sh [step...]
#   steps: builder rootfs initramfs layer disk check   (default: all, in order)
# Env:   HOME_SIZE_GIB (default 64), STEAMOS_PASSWORD (default "steamos"),
#        FORCE_DISK=1 to rebuild steamos.img even if it exists (it holds user
#        state once booted, so it is never overwritten silently),
#        ALLOW_NO_VENUS=1 to build a test layer without work/out/mesa-venus.
#        STEAMAC_GUEST_MODE=native to use installed tools and privileges on ARM64 Linux.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=$REPO/work
. "$REPO/scripts/config.env"

mode=${STEAMAC_GUEST_MODE:-docker}
case $mode in
    docker) ;;
    native)
        if [[ $(uname -s):$(uname -m) != Linux:aarch64 ]]; then
            echo 'Native image assembly requires ARM64 Linux.' >&2
            exit 1
        fi
        ;;
    *) echo 'STEAMAC_GUEST_MODE must be docker or native.' >&2; exit 64 ;;
esac

# Receipts are taken on the host: containers do not need Git/Python installed.
artifacts() { python3 "$REPO/scripts/guest-artifacts.py" "$@"; }

steps=("$@")
[[ ${#steps[@]} -gt 0 ]] || steps=(builder rootfs initramfs layer disk check)

mkdir -p "$WORK/out" "$WORK/cache"

run_image_step() {
    if [[ $mode == native ]]; then
        STEAMAC_WORK="$WORK" "$REPO/scripts/steps/$1"
        return
    fi
    # /src: repo (read-only), /work: work dir. --privileged for loop devices.
    docker run --rm --privileged --platform linux/arm64 \
        -e HOME_SIZE_GIB -e STEAMOS_PASSWORD -e FORCE_DISK -e ALLOW_NO_VENUS -e SOURCE_DATE_EPOCH \
        -e STEAMAC_WORK=/work \
        -v "$REPO:/src:ro" -v "$WORK:/work" \
        "$BUILDER_IMAGE" "/src/scripts/steps/$1"
}

for step in "${steps[@]}"; do
    echo "=== step: $step"
    case $step in
        builder)
            [[ $mode == docker ]] || continue
            docker build --platform linux/arm64 -t "$BUILDER_IMAGE" \
                --build-arg BUILDER_BASE="$BUILDER_BASE" \
                --build-arg DEBIAN_SNAPSHOT="$DEBIAN_SNAPSHOT" \
                --build-arg DESYNC_VERSION="$DESYNC_VERSION" \
                --build-arg DESYNC_SHA256="$DESYNC_SHA256" \
                -f "$REPO/docker/steamac.disk-builder.Dockerfile" "$REPO/docker"
            ;;
        rootfs)    run_image_step 10-rootfs.sh ;;
        initramfs)
            inputs=$(artifacts begin initramfs)
            run_image_step 20-initramfs.sh
            artifacts finish initramfs "$inputs"
            ;;
        layer)
            if [[ ${ALLOW_NO_VENUS:-} == 1 ]]; then
                # Test-only layers must never acquire a release receipt.
                artifacts invalidate layer
            else
                inputs=$(artifacts begin layer)
            fi
            if [[ $mode == native ]]; then
                run_image_step 25-progress-agent.sh
            else
                docker run --rm --platform linux/arm64 \
                    -e SOURCE_DATE_EPOCH -e STEAMAC_WORK=/work \
                    -v "$REPO:/src:ro" -v "$WORK:/work" \
                    "$RUST_IMAGE" /src/scripts/steps/25-progress-agent.sh
            fi
            run_image_step 30-layer.sh
            if [[ ${ALLOW_NO_VENUS:-} != 1 ]]; then
                artifacts finish layer "$inputs"
            fi
            ;;
        disk)      run_image_step 40-disk.sh ;;
        check)     run_image_step 50-check.sh ;;
        *) echo "unknown step $step" >&2; exit 2 ;;
    esac
done
