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
    exit
fi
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

    # Each API selects its own DLL. Dozen must never replace either direct path.
    for arch in ("x86_64-windows", "i386-windows"):
        (payload / arch).mkdir(exist_ok=True)
        for dll in ("d3d9.dll", "d3d11.dll", "d3d12.dll", "dxgi.dll", "vulkan-1.dll",
                    "vulkan_dzn.dll", "DXIL.dll", "dzn_icd.json", "nptunix.dll"):
            (payload / arch / dll).write_text(arch + "/" + dll)
    for lib in ("DXVK", "VKD3D"):
        (stock / stage[lib].with_name("i386-windows")).mkdir()
    (payload / "register.bat").write_text("reg add")
    dozen = stage["stage_tool"](steam, payload, dxmt, dozen=True)
    assert dozen != bundle
    assert "SteamMac D3DMetal (Dozen)" in (dozen / "compatibilitytool.vdf").read_text()
    run = dozen / "tool/run"
    cmd = run.read_text()
    run.write_text(cmd.replace("cat /proc/cmdline", "echo steamac.d3dmetal=1"))
    subprocess.run([run, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
    work = steam / "game-steamac-dozen"
    assert not work.exists()
    run.write_text(cmd.replace("cat /proc/cmdline", "echo steamac.dozen=1"))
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

    # A Proton that resolves symlinks would load the stock DLLs through our tool.
    proton.write_text("unsupported Proton")
    try:
        stage["stage_tool"](steam, payload, dxmt)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted an incompatible Proton")
    assert "echo steamac.d3dmetal=1" in launcher.read_text()
