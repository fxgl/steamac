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
    mkdir -p "$s" "$s/../syswow64"
    rm -f "$s/nptunix.dll"
    echo "$CURRENT_PREFIX_VERSION" > "$p/version"
fi
echo "$1" >> "$p/calls"
if [ "$1" != getcompatpath ]; then
    if [ "${STEAMAC_DOZEN_HWND:-}" = 1 ]; then
        test -s "$s/register-dozen.bat"
        test -s "$s/vulkan_dzn.dll"
        test -s "$s/../syswow64/vulkan_dzn.dll"
    else
        grep -qx payload "$s/nptunix.dll"
    fi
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

    # Each API selects its own DLL. Dozen must never replace either direct path.
    for arch in ("x86_64-windows", "i386-windows"):
        (payload / arch).mkdir(exist_ok=True)
        for dll in ("d3d9.dll", "d3d11.dll", "d3d12.dll", "dxgi.dll", "vulkan-1.dll",
                    "vulkan_dzn.dll", "DXIL.dll", "dzn_icd.json", "nptunix.dll"):
            (payload / arch / dll).write_text(arch + "/" + dll)
    for lib in ("DXVK", "VKD3D"):
        (stock / stage[lib].with_name("i386-windows")).mkdir()
    (payload / "register.bat").write_text("reg add")
    dozen = stage["stage_tool"](steam, payload, dxmt, dozen=True, boot_file=boot)
    assert dozen != bundle
    assert "SteamMac D3DMetal (Dozen)" in (dozen / "compatibilitytool.vdf").read_text()
    run = dozen / "tool/run"
    work = steam / "game-steamac-dozen"
    for version in (None, "11.0-100", "10.0-1"):
        if version:
            (work / "version").write_text(version)
        subprocess.run([run, "run"], env=env, check=True)
        for arch, folder in (("i386-windows", "syswow64"), ("x86_64-windows", "system32")):
            windows = work / "pfx/drive_c/windows" / folder
            for dll in ("nptunix.dll", "vulkan-1.dll", "vulkan_dzn.dll", "DXIL.dll", "dzn_icd.json"):
                assert (windows / dll).read_text() == arch + "/" + dll
            pe = "aarch64-windows" if folder == "system32" else arch
            for dll in ("d3d9.dll", "d3d11.dll", "dxgi.dll", "d3d12.dll"):
                lib = stage["VKD3D"] if dll == "d3d12.dll" else stage["DXVK"]
                assert (dozen / "tool" / lib.with_name(pe) / dll).read_text() == arch + "/" + dll
    assert (work / "calls").read_text().splitlines() == [
        "getcompatpath", "runinprefix", "run", "run", "getcompatpath", "runinprefix", "run"
    ]
    assert not (prefix / "pfx/drive_c/windows/system32/vulkan_dzn.dll").exists()

    # Neither saved selection may activate on an ordinary boot.
    boot.write_text("6de05df6-7dc6-4197-9e97-e74980c120c1\n")
    for entry in (launcher, run):
        subprocess.run([entry, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)

    # The direct tool stages, but the new Dozen payload is incomplete.
    stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    (payload / "i386-windows/DXIL.dll").unlink()
    try:
        stage["stage_tool"](steam, payload, dxmt, dozen=True, boot_file=boot)
    except FileNotFoundError as error:
        assert Path(error.filename).name == "DXIL.dll"
    else:
        raise AssertionError("accepted an incomplete Dozen payload")
    subprocess.run([run, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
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
