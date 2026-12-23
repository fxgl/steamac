#!/bin/sh
# Boot an existing SteamOS disk and stage the opt-in GPTK Proton tool.
# Build with ./build.sh host followed by ./build.sh d3dmetal.
# Set D3DMETAL_FRAMEWORK_PATH to the local Apple evaluation framework.
# Set DMN_LOG=info to trace D3DMetal imports and allocations.
# Prefer the local GPTK tool when built. Otherwise stage the packaged D3D11/12 tool.
# Pass a compiled neptune-d3d12.c as PROBE_EXE to check D3D12 replies and fences at boot.
# GPTK_TEST=1 checks both Windows architectures and shuts down without registering a tool.
# GPTK_BGRA=11, 12 or both adds sharing probes independently of the adapter switches.
set -eu

GPTK_TEST=${GPTK_TEST:-${DOZEN_TEST:-0}}
case $GPTK_TEST in
    0) ;;
    1) [ -z "${3:-}" ] || { echo 'GPTK_TEST already includes the D3D12 probe' >&2; exit 1; } ;;
    *) echo 'GPTK_TEST must be 0 or 1' >&2; exit 1 ;;
esac

case $GPTK_TEST:${GPTK_BGRA:-} in
    0:|1:|1:11|1:12|1:both) ;;
    *) echo 'GPTK_BGRA requires GPTK_TEST=1 and a value of 11, 12 or both' >&2; exit 1 ;;
esac
disk=${1:?usage: sh scripts/test/run-d3dmetal-vm.sh DISK GUEST_ARTIFACTS [PROBE_EXE]}
guest=${2:?pass the directory with Image, initramfs.cpio.gz and steamac-layer.img}
probe=${3:-}
: "${D3DMETAL_FRAMEWORK_PATH:?set this to D3DMetal.framework in the Apple evaluation environment}"
test -f "$disk" || { echo "missing SteamOS disk: $disk" >&2; exit 1; }
test -f "$D3DMETAL_FRAMEWORK_PATH/Versions/A/D3DMetal" || {
    echo "missing D3DMetal binary in $D3DMETAL_FRAMEWORK_PATH" >&2
    exit 1
}
disk=$(cd "$(dirname "$disk")" && pwd)/$(basename "$disk")
guest=$(cd "$guest" && pwd)

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=$root/work/out
render_server=${RENDER_SERVER_EXEC_PATH:-$out/host/libexec/virgl_render_server}
adapter=${NPT_D3D12_LIBRARY_PATH:-$out/host/lib/libd3dmetal-native.dylib}
helper=$root/guest/layer/usr/lib/steamac/stage-d3dmetal-tool.py
payload=$out/gptk
unified=1
if [ "$GPTK_TEST" = 0 ] && [ ! -d "$payload" ]; then
    payload=$out/neptune-payload
    unified=0
fi
for input in "$guest/Image" "$guest/initramfs.cpio.gz" "$guest/steamac-layer.img" \
    "$adapter" "$render_server" "$out/steamac-vm"; do
    test -f "$input" || { echo "missing $input (see ./build.sh d3dmetal)" >&2; exit 1; }
done
for executable in "$render_server" "$out/steamac-vm"; do
    test -x "$executable" || { echo "not executable: $executable" >&2; exit 1; }
done

python3 - "$helper" "$payload" "$unified" "$GPTK_TEST" <<'PY'
import runpy
import sys
from pathlib import Path

payload_files = runpy.run_path(sys.argv[1])["payload_files"]
for path in payload_files(Path(sys.argv[2]), unified=sys.argv[3] == "1", probes=sys.argv[4] == "1"):
    if not path.is_file() or not path.stat().st_size:
        raise SystemExit(f"Missing or empty GPTK file {path}. Build with ./build.sh d3dmetal.")
PY

case ${GPTK_BGRA:-} in
    12|both) test -s "$payload/bgra-present.exe" || {
        echo 'Missing bgra-present.exe; rebuild with ./build.sh d3dmetal' >&2; exit 1
    } ;;
esac
run=$(mktemp -d "$root/work/d3dmetal-vm.XXXXXXXX")
share=$run/share
mkdir "$share"
cp "$helper" "$share/"
if [ "$unified" = 1 ]; then touch "$share/unified"; fi
# Follow a linked output directory so the guest gets files it can resolve.
cp -cRH "$payload" "$share/payload"
if [ "$GPTK_TEST" = 1 ]; then
    cp "$here/test-gptk.sh" "$share/"
    case ${GPTK_BGRA:-} in 11|both) touch "$share/check-bgra11" ;; esac
    case ${GPTK_BGRA:-} in 12|both) touch "$share/check-bgra12" ;; esac
fi
if [ -n "$probe" ]; then
    cp "$probe" "$share/probe.exe"
fi
cat > "$share/run.sh" <<'GUEST'
#!/bin/sh
set -eu
exec > /mnt/guest.log 2>&1
if [ -f /mnt/test-gptk.sh ]; then
    # Probes need Gamescope's X server. Keep Steam out of this temporary boot.
    trap 'systemctl --no-block poweroff' EXIT
    ln -s /dev/null /run/systemd/user/steam.service
    systemctl --no-block start graphical.target
    status=0
    echo 'SteamAC Dozen probes begin' >/dev/console
    runuser -u steamos -- env HOME=/home/steamos /bin/sh /mnt/test-gptk.sh || status=$?
    echo 'SteamAC Dozen probes end' >/dev/console
    echo "GPTK probe status $status"
    exit "$status"
fi
tool=
set -- /mnt/payload
if [ -f /mnt/unified ]; then set -- "$@" --gptk; fi
if bundle=$(runuser -u steamos -- env HOME=/home/steamos python3 /mnt/stage-d3dmetal-tool.py "$@"); then
    tool=$bundle/tool
    printf 'Staged GPTK Proton tool %s\n' "$tool"
else
    printf 'Could not stage the GPTK Proton tool\n'
fi
systemctl --no-block start graphical.target
if [ -n "$tool" ] && [ -f /mnt/probe.exe ]; then
    tmp=$(mktemp -d /tmp/steamac-d3dmetal-probe.XXXXXXXX)
    cp /mnt/probe.exe "$tmp/probe.exe"
    mkdir "$tmp/runtime" "$tmp/compat"
    chmod 700 "$tmp/runtime"
    chown -R steamos:steamos "$tmp"
    for attempt in $(seq 1 45); do
        [ ! -S /tmp/.X11-unix/X0 ] || break
        sleep 1
    done
    cd "$tmp"
    set -- "$tmp/probe.exe"
    if [ -f /mnt/unified ]; then set -- "$@" --unified; fi
    status=0
    runuser -u steamos -- env HOME=/home/steamos DISPLAY=:0 XDG_RUNTIME_DIR="$tmp/runtime" \
        STEAM_COMPAT_CLIENT_INSTALL_PATH=/home/steamos/.local/share/Steam \
        STEAM_COMPAT_DATA_PATH="$tmp/compat" WINEDLLOVERRIDES='mscoree,mshtml=' WINEDEBUG=-all \
        timeout --kill-after=5 45 "$tool/run" run "$@" || status=$?
    if [ -f d3d12-windowless.log ]; then
        cat d3d12-windowless.log
    fi
    if [ "$status" -eq 0 ] && grep -Fq 'D3D12 queue fence signalled' d3d12-windowless.log; then
        printf 'D3DMetal round-trip probe passed\n'
    else
        printf 'D3DMetal round-trip probe failed (runner status %s)\n' "$status"
        exit 1
    fi
fi
GUEST

export STEAMAC_DEFAULTS_DOMAIN=es.fxgam.steamac.d3dmetal-test STEAMAC_SENTRY=0
# Waiting for the previous presentation can turn 60 Hz into 40 Hz on a 120 Hz Mac.
# Set STEAMAC_EVEN_PACING=1 to compare with the launcher's minimum frame duration.
export STEAMAC_EVEN_PACING=${STEAMAC_EVEN_PACING:-0}
export RENDER_SERVER_EXEC_PATH="$render_server" NPT_D3D12_LIBRARY_PATH="$adapter"

vulkan_driver=moltenvk
if [ -f "$out/host/lib/libvulkan_kosmickrisp.dylib" ]; then
    vulkan_driver=kosmickrisp
fi

# The only writable VM disk is the caller's disk. The launcher's disk lock
# handles concurrent launches.
# This runner stages the selected payload itself, not the one in the normal guest layer.
cmdline='console=hvc0 loglevel=4 rootwait steamac.gptk=0 systemd.run="/usr/bin/mount -t virtiofs macshare /mnt" systemd.run="/bin/sh /mnt/run.sh" systemd.run_success_action=none systemd.run_failure_action=none'
echo "D3DMetal run logs: $run"
set -- "$out/steamac-vm" --kernel "$guest/Image" --initrd "$guest/initramfs.cpio.gz" \
    --cmdline "$cmdline" --disk "$disk" --disk "$guest/steamac-layer.img:ro" \
    --share "$share" --no-share-library --mem 12288 --cpus 8 --display 1280x800 \
    --gptk "$D3DMETAL_FRAMEWORK_PATH" --vulkan-driver "$vulkan_driver" --no-ssh --no-crash-reports --perf-stats \
    --control-fifo "$run/control" --log "$run/console.log"
if [ "$GPTK_TEST" = 1 ]; then
    "$@" --headless >"$run/launcher.log" 2>&1
    grep -qx 'GPTK probe status 0' "$share/guest.log" || {
        echo "GPTK probe failed, see $share/guest.log" >&2
        exit 1
    }
    sh "$root/tests/graphics/neptune/display_buffer_export.sh" "$share/guest.log" "$run/console.log"
    # A successful Present can still leave the host waiting on a truncated
    # event token. Check after shutdown so worker teardown is covered too.
    awk '/no completion in .*retiring as device-lost|Neptune worker .* (did not exit|died on signal)/ {
        print; failed = 1
    } END { exit failed }' "$run/launcher.log" >&2
else
    exec "$@" >"$run/launcher.log" 2>&1
fi
