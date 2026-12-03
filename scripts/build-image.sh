#!/bin/bash
# Build the guest disk artifacts for steamac.
#
#   work/out/steamos.img          raw sparse GPT disk  -> guest /dev/vda
#   work/out/initramfs.cpio.gz    boot stage (busybox + guest/initramfs/init)
#   work/out/steamac-layer.img    read-only erofs /usr layer -> guest /dev/vdb
#                                 (includes guest/progress-agent, built in Rust)
#
# By default, loop/mkfs/btrfs work runs in a privileged linux/arm64 container
# built from docker/steamac.disk-builder.Dockerfile (pinned). Idempotent: the verified
# rootfs reconstruction is cached in work/cache/, everything else is rebuilt.
#
# Usage: scripts/build-image.sh [step...]
#   steps: builder rootfs initramfs layer disk check   (default: all, in order)
# Env:   HOME_SIZE_GIB (default 64), STEAMOS_PASSWORD (default "steamos"),
#        FORCE_DISK=1 to rebuild steamos.img even if it exists (it holds user
#        state once booted, so it is never overwritten silently),
#        ALLOW_NO_VENUS=1 to build a test layer without work/out/mesa-venus.
#        STEAMAC_GUEST_MODE=native for test builds with installed tools on ARM64 Linux.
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
    elif [[ $1 == 25-progress-agent.sh ]]; then
        docker run --rm --platform linux/arm64 \
            -e SOURCE_DATE_EPOCH -e STEAMAC_WORK=/work \
            -v "$REPO:/src:ro" -v "$WORK:/work" \
            "$RUST_IMAGE" "/src/scripts/steps/$1"
    else
        # Only the disk builder needs privileges for loop devices.
        docker run --rm --privileged --platform linux/arm64 \
            -e HOME_SIZE_GIB -e STEAMOS_PASSWORD -e FORCE_DISK -e ALLOW_NO_VENUS -e SOURCE_DATE_EPOCH \
            -e STEAMAC_WORK=/work \
            -v "$REPO:/src:ro" -v "$WORK:/work" \
            "$BUILDER_IMAGE" "/src/scripts/steps/$1"
    fi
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
        initramfs|layer)
            # Native packages may differ from the snapshot in the release source archive.
            inputs=
            if [[ $mode == native || ( $step == layer && ${ALLOW_NO_VENUS:-} == 1 ) ]]; then
                artifacts invalidate "$step"
                if [[ $step == layer && ${ALLOW_NO_VENUS:-} != 1 ]]; then
                    artifacts check mesa
                    artifacts check neptune
                fi
            else
                inputs=$(artifacts begin "$step")
            fi
            if [[ $step == initramfs ]]; then
                run_image_step 20-initramfs.sh
            else
                run_image_step 25-progress-agent.sh
                run_image_step 30-layer.sh
            fi
            if [[ -n $inputs ]]; then
                artifacts finish "$step" "$inputs"
            fi
            ;;
        disk)      run_image_step 40-disk.sh ;;
        check)     run_image_step 50-check.sh ;;
        *) echo "unknown step $step" >&2; exit 2 ;;
    esac
done
