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
    timeout --kill-after=5 60 "$bundle/tool/run" run cmd.exe /d /c "Z:$tmp/$1.exe${4:+ $4}" || status=$?
    if [ "$status" -ne 0 ]; then
        for log in "$1"_*.log; do
            [ ! -f "$log" ] || tail -40 "$log"
        done
    fi
    cat "$3"
    mv "$3" "$1.log"
    [ "$status" -eq 0 ]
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
    run_probe "d3d11-$arch" "$arch-windows/d3d11.exe" d3d11-device.log --unified
    grep -Fq 'D3D11 device created without Vulkan' "d3d11-$arch.log"
    grep -Fq 'D3D11 large staging map passed' "d3d11-$arch.log"
done
run_probe d3d12 d3d12.exe d3d12-windowless.log --unified
grep -Fq 'D3D12 queue fence signalled' d3d12.log
run_probe d3d10 d3d10.exe d3d10-device.log
grep -Fq 'D3D10 GPU readback passed' d3d10.log
grep -Fq 'D3D10 and D3D10.1 devices created via Dozen' d3d10.log
