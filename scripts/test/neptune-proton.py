#!/usr/bin/env python3
"""Exercise the D3DMetal tool against a disposable Proton install and prefix."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

here = Path(__file__).resolve().parent
stage = runpy.run_path(here / "stage-d3dmetal-tool.py")
dxmt = runpy.run_path(str(here.parents[1] / "guest/layer/usr/lib/steamac/steam-dxmt-tool"))

with tempfile.TemporaryDirectory() as tmp:
    steam = Path(tmp) / "Fake Steam"
    stock = steam / "steamapps/common" / stage["PROTON"]
    payload = Path(tmp) / "payload"
    for path in ("files/bin-arm64/wine", "run", "transport/x86_64-windows/nptunix.dll",
                 *stage["OVERLAYS"].values()):
        (stock / path).parent.mkdir(parents=True, exist_ok=True)
        (stock / path).write_text("stock")
    for path in ("x86_64-windows/nptunix.dll", "aarch64-windows/nptunix.dll", "aarch64-unix/nptunix.so",
                 *("x86_64-windows/" + dll for dll in stage["OVERLAYS"])):
        (payload / path).parent.mkdir(parents=True, exist_ok=True)
        (payload / path).write_text("payload")
    (stock / "toolmanifest.vdf").write_text(dxmt["COMMANDLINE"])
    proton = stock / "proton"
    proton.write_text("""#!/bin/sh
set -eu
# Proton(os.path.dirname(sys.argv[0]))
if [ "$1" = stock ]; then
    test "$STEAM_COMPAT_DATA_PATH" = "$2"
    exit
fi
CURRENT_PREFIX_VERSION="11.0-100"
p=$STEAM_COMPAT_DATA_PATH
s=$p/pfx/drive_c/windows/system32
if [ "$(cat "$p/version" 2>/dev/null)" != "$CURRENT_PREFIX_VERSION" ]; then
    mkdir -p "$s"
    rm -f "$s/nptunix.dll"
    echo "$CURRENT_PREFIX_VERSION" > "$p/version"
fi
echo "$1" >> "$p/calls"
[ "$1" = getcompatpath ] || grep -qx payload "$s/nptunix.dll"
""")
    proton.chmod(0o755)
    bundle = stage["stage_tool"](steam, payload, dxmt)
    launcher = bundle / "tool/run"
    env = dict(os.environ, STEAM_COMPAT_DATA_PATH=str(steam / "game"))
    prefix = steam / "game-steamac-d3dmetal"
    script = launcher.read_text()
    launcher.write_text(script.replace("cat /proc/cmdline", "echo ordinary-boot"))
    subprocess.run([launcher, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
    assert not prefix.exists()
    launcher.write_text(script.replace("cat /proc/cmdline", "echo steamac.d3dmetal=1"))
    for version in (None, "11.0-100", "10.0-1"):
        if version:
            (prefix / "version").write_text(version)
        subprocess.run([launcher, "run"], env=env, check=True)
    assert (prefix / "calls").read_text().splitlines() == ["getcompatpath", "run", "run", "getcompatpath", "run"]
    assert (stock / "transport/x86_64-windows/nptunix.dll").read_text() == "stock"
    assert (stock / "run").read_text() == "stock"

    # A Proton that resolves symlinks would load the stock DLLs through our tool.
    proton.write_text("unsupported Proton")
    try:
        stage["stage_tool"](steam, payload, dxmt)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted an incompatible Proton")
    assert "echo steamac.d3dmetal=1" in launcher.read_text()
