#!/bin/sh
# Inside SteamOS, run from a clean directory so DLLs must come from Proton.
set -eu
tmp=$(mktemp -d /tmp/steamac-gptk.XXXXXXXX)
cd "$tmp"
bundle=$(python3 /mnt/stage-d3dmetal-tool.py /mnt/payload --gptk "$tmp")
mkdir runtime compat
export DISPLAY=:1 XDG_RUNTIME_DIR="$tmp/runtime"
export STEAM_COMPAT_CLIENT_INSTALL_PATH="$HOME/.local/share/Steam"
export STEAM_COMPAT_DATA_PATH="$tmp/compat" WINEDLLOVERRIDES='mscoree,mshtml=' WINEDEBUG=-all,+debugstr
for attempt in $(seq 1 60); do
    [ ! -S /tmp/.X11-unix/X1 ] || break
    sleep 1
done
run_probe() {
    echo "Checking $1"
    cp "/mnt/payload/$2" "$1.exe"
    status=0
    timeout --kill-after=5 60 "$bundle/tool/run" run cmd.exe /d /c "Z:$tmp/$1.exe${4:+ $4}" \
        >"$1-runtime.log" 2>&1 || status=$?
    cat "$1-runtime.log"
    if [ "$status" -ne 0 ]; then
        for log in "$1"_*.log; do
            [ ! -f "$log" ] || tail -40 "$log"
        done
    fi
    cat "$3"
    mv "$3" "$1.log"
    [ "$status" -eq 0 ]
}
# Present can return success when the display path drops frames. Check the
# window of this probe, not just another program's X11 connection.
check_window() {
    grep -F 'neptune unixlib wsi: initialized for window' "$1-runtime.log" | grep -Fq ", $2," || {
        echo "Missing Neptune window for $1 at $2" >&2
        exit 1
    }
}
for arch in i386 x86_64; do
    run_probe "$arch" "$arch-windows/probe.exe" dozen-windowless.log
    grep -Fq 'Dozen Vulkan GPU readback passed' "$arch.log"
    grep -Fq 'Persistent pooled copy passed' "$arch.log"
    grep -Fq 'Persistent dedicated copy passed' "$arch.log"
    run_probe "graphics-$arch" "$arch-windows/graphics-tests.exe" graphics.log \
        '[graphics] --out graphics.log --colour-mode none --durations yes'
    run_probe "d3d9-$arch" "$arch-windows/d3d9.exe" d3d9-present.log
    grep -Fq 'D3D9 presented 120 frames via Dozen and D3D12' "d3d9-$arch.log"
    flags=--unified
    if [ -f /mnt/check-bgra11 ]; then flags="$flags --legacy-bgra"; fi
    run_probe "d3d11-$arch" "$arch-windows/d3d11.exe" d3d11-device.log "$flags"
    if [ -f /mnt/check-bgra11 ]; then
        grep -Fq 'D3D11 legacy BGRA passed' "d3d11-$arch.log"
        check_window "d3d11-$arch" 256x128
    fi
    grep -Fq 'D3D11 device created without Vulkan' "d3d11-$arch.log"
    grep -Fq 'D3D11 large staging map passed' "d3d11-$arch.log"
done
run_probe d3d12 d3d12.exe d3d12-windowless.log --unified
grep -Fq 'D3D12 queue fence signalled' d3d12.log
if [ -f /mnt/check-bgra12 ]; then
    run_probe bgra-d3d12 bgra-present.exe bgra-present.log
    grep -Fq 'D3D12 BGRA presented 12 frames across resize' bgra-d3d12.log
    check_window bgra-d3d12 256x128
    check_window bgra-d3d12 192x96
fi
run_probe d3d10 d3d10.exe d3d10-device.log
grep -Fq 'D3D10 GPU readback passed' d3d10.log
grep -Fq 'D3D10 and D3D10.1 devices created via Dozen' d3d10.log
