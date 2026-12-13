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
    proton.write_text(r"""#!/bin/sh
set -eu
# Proton(os.path.dirname(sys.argv[0]))
if [ "$1" = stock ]; then
    test "$STEAM_COMPAT_DATA_PATH" = "$2"
    test "$WINEDLLOVERRIDES" = 'mscoree,mshtml='
    exit
fi
case ";$WINEDLLOVERRIDES;" in
    *";d3d10core=;"*) ;;
    *) exit 1 ;;
esac
CURRENT_PREFIX_VERSION="11.0-100"
p=$STEAM_COMPAT_DATA_PATH
s=$p/pfx/drive_c/windows/system32
if [ "$(cat "$p/version" 2>/dev/null)" != "$CURRENT_PREFIX_VERSION" ]; then
    mkdir -p "$s"
    rm -f "$s/nptunix.dll"
    echo "$CURRENT_PREFIX_VERSION" > "$p/version"
fi
echo "$1" >> "$p/calls"
if [ "$1" != getcompatpath ]; then
    grep -qx payload "$s/nptunix.dll"
fi
""")
    proton.chmod(0o755)
    boot = steam / "boot_id"
    boot.write_text("22465e19-b338-4182-b8cf-c9c70c323fa5\n")
    bundle = stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    launcher = bundle / "tool/run"
    env = dict(os.environ, STEAM_COMPAT_DATA_PATH=str(steam / "game"), WINEDLLOVERRIDES="mscoree,mshtml=")
    prefix = steam / "game-steamac-d3dmetal"
    for version in (None, "11.0-100", "10.0-1"):
        if version:
            (prefix / "version").write_text(version)
        subprocess.run([launcher, "run"], env=env, check=True)
    assert (prefix / "calls").read_text().splitlines() == ["getcompatpath", "run", "run", "getcompatpath", "run"]
    assert (stock / "transport/x86_64-windows/nptunix.dll").read_text() == "stock"
    assert (stock / "run").read_text() == "stock"

    # A failed update on the next boot must use the original prefix.
    boot.write_text("6de05df6-7dc6-4197-9e97-e74980c120c1\n")
    (payload / "aarch64-unix/nptunix.so").unlink()
    try:
        stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    except FileNotFoundError:
        pass
    else:
        raise AssertionError("accepted an incomplete payload")
    subprocess.run([launcher, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
    boot.unlink()
    subprocess.run([launcher, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)

    # A Proton that resolves symlinks would load the stock DLLs through our tool.
    proton.write_text("unsupported Proton")
    try:
        stage["stage_tool"](steam, payload, dxmt)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted an incompatible Proton")
