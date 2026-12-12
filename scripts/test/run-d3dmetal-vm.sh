#!/bin/sh
# Boot an existing SteamOS disk and stage the opt-in D3DMetal Proton tool.
# Build with ./build.sh host followed by ./build.sh d3dmetal.
# Set D3DMETAL_FRAMEWORK_PATH to the local Apple evaluation framework.
# Set DMN_LOG=info to trace D3DMetal imports and allocations.
# Select "SteamMac D3DMetal" for the game in Steam.
# Pass a compiled neptune-d3d12.c as PROBE_EXE to check D3D12 replies and fences at boot.
# Set DOZEN_DIR to the build-neptune-dozen.sh payload for Windows Vulkan and D3D9.
# DOZEN_TEST=1 checks both Windows architectures and shuts down without registering a tool.
set -eu

case ${DOZEN_TEST:-0} in
    0) ;;
    1) : "${DOZEN_DIR:?set DOZEN_DIR for the Dozen smoke test}"
       [ -z "${3:-}" ] || { echo 'DOZEN_TEST already includes the D3D12 probe' >&2; exit 1; } ;;
    *) echo 'DOZEN_TEST must be 0 or 1' >&2; exit 1 ;;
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
payload=$out/neptune-payload
for input in "$guest/Image" "$guest/initramfs.cpio.gz" "$guest/steamac-layer.img" \
    "$adapter" "$render_server" "$out/steamac-vm" \
    "$payload/x86_64-windows/d3d11.dll" "$payload/x86_64-windows/dxgi.dll" \
    "$payload/x86_64-windows/d3d12.dll" "$payload/x86_64-windows/nptunix.dll" \
    "$payload/aarch64-windows/nptunix.dll" "$payload/aarch64-unix/nptunix.so"; do
    test -f "$input" || { echo "missing $input (see ./build.sh d3dmetal)" >&2; exit 1; }
done
for executable in "$render_server" "$out/steamac-vm"; do
    test -x "$executable" || { echo "not executable: $executable" >&2; exit 1; }
done

# An ordinary host rebuild can leave an older Intel worker next to a Venus-only dylib.
python3 - "$out/host/lib" <<'PY'
import ctypes
import sys
from pathlib import Path

lib = Path(sys.argv[1])
try:
    ctypes.CDLL(str(lib / "libepoxy.0.dylib"))
    renderer = ctypes.CDLL(str(lib / "libvirglrenderer.1.dylib"))
except OSError as error:
    raise SystemExit(f"Could not load the host renderer: {error}") from error
query = renderer.virgl_renderer_get_cap_set
query.argtypes = (ctypes.c_uint, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint))
query.restype = None
version, size = ctypes.c_uint(), ctypes.c_uint()
query(7, ctypes.byref(version), ctypes.byref(size))
if size.value == 0:
    raise SystemExit("Host renderer has no Neptune capset. Build with ./build.sh d3dmetal.")
PY

run=$(mktemp -d "$root/work/d3dmetal-vm.XXXXXXXX")
share=$run/share
mkdir "$share"
cp "$here/stage-d3dmetal-tool.py" "$share/"
dozen_boot=
if [ -n "${DOZEN_DIR:-}" ]; then
    dozen_boot='steamac.dozen=1 '
    mkdir -p "$share/dozen/aarch64-unix"
    cp "$DOZEN_DIR/register.bat" "$share/dozen/"
    cp "$DOZEN_DIR/aarch64-unix/nptunix.so" "$share/dozen/aarch64-unix/"
    for arch in i386-windows x86_64-windows; do
        mkdir "$share/dozen/$arch"
        for file in d3d9.dll d3d11.dll d3d12.dll dxgi.dll nptunix.dll vulkan-1.dll vulkan_dzn.dll DXIL.dll dzn_icd.json; do
            cp "$DOZEN_DIR/$arch/$file" "$share/dozen/$arch/"
        done
        if [ "${DOZEN_TEST:-0}" = 1 ]; then
            cp "$DOZEN_DIR/$arch/probe.exe" "$share/dozen/$arch/"
        fi
    done
    if [ "${DOZEN_TEST:-0}" = 1 ]; then
        cp "$DOZEN_DIR/d3d9.exe" "$DOZEN_DIR/d3d11.exe" "$DOZEN_DIR/d3d12.exe" "$share/dozen/"
        cp "$here/test-dozen.sh" "$share/test-dozen.sh"
    fi
fi
cp -R "$payload/" "$share/payload"
if [ -n "$probe" ]; then
    cp "$probe" "$share/probe.exe"
fi
cat > "$share/run.sh" <<'GUEST'
#!/bin/sh
set -eu
exec > /mnt/guest.log 2>&1
if [ -f /mnt/test-dozen.sh ]; then
    systemctl --no-block start graphical.target
    status=0
    runuser -u steamos -- env HOME=/home/steamos /bin/sh /mnt/test-dozen.sh || status=$?
    echo "Dozen probe status $status"
    systemctl --no-block poweroff
    exit "$status"
fi
if ! bundle=$(runuser -u steamos -- env HOME=/home/steamos python3 /mnt/stage-d3dmetal-tool.py /mnt/payload); then
    printf 'Could not stage the D3DMetal Proton tool\n'
    systemctl --no-block start graphical.target
    exit 0
fi
if [ -d /mnt/dozen ]; then
    if ! runuser -u steamos -- env HOME=/home/steamos python3 /mnt/stage-d3dmetal-tool.py /mnt/dozen --dozen; then
        echo 'Could not stage the Dozen Proton tool'
    fi
fi
tool=$bundle/tool
printf 'Staged D3DMetal Proton tool %s\n' "$tool"
systemctl --no-block start graphical.target
if [ -f /mnt/probe.exe ]; then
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
    status=0
    runuser -u steamos -- env HOME=/home/steamos DISPLAY=:0 XDG_RUNTIME_DIR="$tmp/runtime" \
        STEAM_COMPAT_CLIENT_INSTALL_PATH=/home/steamos/.local/share/Steam \
        STEAM_COMPAT_DATA_PATH="$tmp/compat" WINEDLLOVERRIDES='mscoree,mshtml=' WINEDEBUG=-all \
        timeout --kill-after=5 45 "$tool/run" run "$tmp/probe.exe" || status=$?
    if [ -f d3d12-windowless.log ]; then
        cat d3d12-windowless.log
    fi
    if [ "$status" -eq 0 ] && grep -Fq 'D3D12 queue fence signalled' d3d12-windowless.log; then
        printf 'D3DMetal round-trip probe passed\n'
    else
        printf 'D3DMetal round-trip probe failed (runner status %s)\n' "$status"
    fi
fi
GUEST

export STEAMAC_DEFAULTS_DOMAIN=es.fxgam.steamac.d3dmetal-test STEAMAC_SENTRY=0
# Waiting for the previous presentation can turn 60 Hz into 40 Hz on a 120 Hz Mac.
# Set STEAMAC_EVEN_PACING=1 to compare with the launcher's minimum frame duration.
export STEAMAC_EVEN_PACING=${STEAMAC_EVEN_PACING:-0}
export STEAMAC_NEPTUNE=1 NPT_CAPSET_D3D12=1 NPT_BACKEND=d3dmetal
export RENDER_SERVER_EXEC_PATH="$render_server"
export D3DMETAL_FRAMEWORK_PATH
export NPT_D3D12_LIBRARY_PATH="$adapter" NPT_D3D11_LIBRARY_PATH="$adapter" NPT_DXGI_LIBRARY_PATH="$adapter"

vulkan_driver=moltenvk
if [ -f "$out/host/lib/libvulkan_kosmickrisp.dylib" ]; then
    vulkan_driver=kosmickrisp
fi

# The only writable VM disk is the caller's disk. The launcher's disk lock
# handles concurrent launches.
cmdline='console=hvc0 loglevel=4 rootwait steamac.d3dmetal=1 '"$dozen_boot"'systemd.run="/usr/bin/mount -t virtiofs macshare /mnt" systemd.run="/bin/sh /mnt/run.sh" systemd.run_success_action=none systemd.run_failure_action=none'
echo "D3DMetal run logs: $run"
set -- "$out/steamac-vm" --kernel "$guest/Image" --initrd "$guest/initramfs.cpio.gz" \
    --cmdline "$cmdline" --disk "$disk" --disk "$guest/steamac-layer.img:ro" \
    --share "$share" --no-share-library --mem 12288 --cpus 8 --display 1280x800 \
    --vulkan-driver "$vulkan_driver" --no-ssh --no-crash-reports --perf-stats \
    --control-fifo "$run/control" --log "$run/console.log"
if [ "${DOZEN_TEST:-0}" = 1 ]; then
    "$@" >"$run/launcher.log" 2>&1
    grep -qx 'Dozen probe status 0' "$share/guest.log" || {
        echo "Dozen probe failed, see $share/guest.log" >&2
        exit 1
    }
else
    exec "$@" >"$run/launcher.log" 2>&1
fi
