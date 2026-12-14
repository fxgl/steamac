#!/usr/bin/env bash
# Build everything steamac needs, in dependency order. Each step is idempotent and can be
# re-run on its own (see manual/building.md). Needs: macOS 15+ on Apple silicon, Xcode, Homebrew,
# rustup, OrbStack (or another Docker with arm64 + privileged containers).
#
#   ./build.sh            host stack, guest kernel, guest Venus Mesa, disk image
#   ./build.sh host       only the macOS side (MoltenVK, KosmicKrisp on macOS 26+, libepoxy,
#                         virglrenderer, D3DMetal worker and adapter, libkrun, launcher)
#   ./build.sh guest      only the guest side (kernel, rootfs, Mesa, Neptune, initramfs, layer, disk)
#   ./build.sh guest-artifacts  guest artifacts for packaging, without building a SteamOS disk
#   ./build.sh dxmt       DXMT host executor + guest dlls/unixlib (requires Rosetta and linux/amd64 Docker)
#   ./build.sh d3dmetal   D3DMetal renderer, adapter and Neptune payload (local GPTK tool with DXIL validators)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

renderer() {
    host/virglrenderer/build.sh --neptune
    host/virglrenderer/build-neptune-d3dmetal.sh
}

host() {
    host/moltenvk/build.sh
    # KosmicKrisp needs Metal 4 (macOS 26+); without it the app offers MoltenVK only.
    if (($(sw_vers -productVersion | cut -d. -f1) >= 26)); then
        host/kosmickrisp/build.sh
    else
        echo "KosmicKrisp skipped: needs macOS 26 or newer" >&2
    fi
    host/libepoxy/build.sh
    renderer
    host/libkrun/build.sh
    host/shader-store/build.sh
    host/launcher/build.sh
}

guest_artifacts() {
    guest/kernel/build.sh
    scripts/build-image.sh builder rootfs
    # An explicit image override still goes through Mesa's verifier.
    if [[ -z ${ROOTFS_IMG:-} ]] && python3 scripts/guest-artifacts.py check mesa >/dev/null 2>&1; then
        echo ">> guest Mesa: reused verified libraries"
    else
        guest/mesa/build.sh
    fi
    guest/neptune/build.sh
    scripts/build-image.sh initramfs layer
}

guest() {
    guest_artifacts
    scripts/build-image.sh disk check
}

case ${1:-all} in
    host) host ;;
    guest) guest ;;
    guest-artifacts) guest_artifacts ;;
    dxmt) host/dxmt/build.sh ;;
    d3dmetal)
        if [[ -n ${DXIL_DLL:-} || -n ${DXIL_X86:-} ]]; then
            guest/neptune/build.sh --gptk
        else
            guest/neptune/build.sh
        fi
        renderer
        ;;
    all) guest; host ;;  # Launcher packaging requires current guest artifacts.
    *) echo "usage: $0 [all|host|guest|guest-artifacts|dxmt|d3dmetal]" >&2; exit 64 ;;
esac
