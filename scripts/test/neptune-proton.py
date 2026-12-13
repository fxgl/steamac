#!/usr/bin/env python3
"""Exercise the D3DMetal tool against a disposable Proton install and prefix."""
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import uuid

helpers = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac"
helper = helpers / "stage-d3dmetal-tool.py"
stage = runpy.run_path(helper)
dxmt = runpy.run_path(helpers / "steam-dxmt-tool")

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
    test -z "${STEAMAC_GPTK_RUN:-}"
    exit
fi
case ";$WINEDLLOVERRIDES;" in
    *";d3d10core=;"*) ;;
    *) exit 1 ;;
esac
CURRENT_PREFIX_VERSION="11.0-100"
p=$STEAM_COMPAT_DATA_PATH
case "$p:$1" in
    *-steamac-d3dmetal:run|*-steamac-d3dmetal:waitforexitandrun)
        test "${STEAMAC_GPTK_RUN:-}" = 1 ;;
    *) test -z "${STEAMAC_GPTK_RUN:-}" ;;
esac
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
        cmp "$s/nptunix.dll" "$(dirname "$0")/transport/x86_64-windows/nptunix.dll"
    fi
fi
""")
    proton.chmod(0o755)
    boot = steam / "boot_id"
    boot.write_text(str(uuid.uuid4()))
    bundle = stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    launcher = bundle / "tool/run"
    env = dict(os.environ, STEAM_COMPAT_DATA_PATH=str(steam / "game"), WINEDLLOVERRIDES="mscoree,mshtml=",
               STEAMAC_GPTK_RUN="1")
    prefix = steam / "game-steamac-d3dmetal"
    for version, verb in ((None, "run"), ("11.0-100", "waitforexitandrun"), ("10.0-1", "run")):
        if version:
            (prefix / "version").write_text(version)
        subprocess.run([launcher, verb], env=env, check=True)
    subprocess.run([launcher, "runinprefix", "winecfg.exe"], env=env, check=True)
    assert (prefix / "calls").read_text().splitlines() == [
        "getcompatpath", "run", "waitforexitandrun", "getcompatpath", "run", "runinprefix"
    ]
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

    # A normal Steam start stages only direct D3DMetal, and only for the exact flag.
    boot.write_text(str(uuid.uuid4()))
    cmdline = steam / "cmdline"
    boot_env = dict(env, STEAMAC_CMDLINE=str(cmdline), STEAMAC_STEAM_ROOT=str(steam),
                    STEAMAC_BOOT_ID_FILE=str(boot), STEAMAC_NEPTUNE_DIR=str(payload))

    def boot_stage(cmdline_text):
        cmdline.write_text(cmdline_text)
        return subprocess.run([sys.executable, helper, "--boot"], env=boot_env, capture_output=True, text=True)

    def stock_only(entry):
        subprocess.run([entry, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)

    for value in ("rootwait", "steamac.gptk=0", "steamac.gptk=10", "xsteamac.gptk=1",
                  'systemd.run="echo steamac.gptk=1 hello"'):
        boot_stage(value).check_returncode()
        for entry in (launcher, run):
            stock_only(entry)
    boot_stage("rootwait steamac.gptk=1 quiet").check_returncode()
    subprocess.run([launcher, "run"], env=env, check=True)
    stock_only(run)
    assert (bundle / "tool" / stage["DXVK"] / "d3d11.dll").read_text() == "x86_64-windows/d3d11.dll"
    assert not (bundle / "tool/dozen").exists()

    # Even a failed update within this boot must leave the saved selection usable on stock.
    missing = payload / "aarch64-unix/nptunix.so"
    missing.rename(missing.with_suffix(".bak"))
    failure = boot_stage("steamac.gptk=1")
    assert failure.returncode and str(missing) in failure.stderr
    stock_only(launcher)
    missing.with_suffix(".bak").rename(missing)
    boot_stage("steamac.gptk=1").check_returncode()
    subprocess.run([launcher, "run"], env=env, check=True)

    # An incomplete update must leave only the affected tool on stock Proton.
    for failed, other, missing in (
        (launcher, run, "aarch64-windows/nptunix.dll"),
        (run, launcher, "i386-windows/DXIL.dll"),
    ):
        boot.write_text(str(uuid.uuid4()))
        file = payload / missing
        data = file.read_bytes()
        file.unlink()
        try:
            stage["stage_tool"](steam, payload, dxmt, dozen=failed == run, boot_file=boot)
        except FileNotFoundError as error:
            assert Path(error.filename) == file
        else:
            raise AssertionError(f"accepted a payload missing {missing}")
        stage["stage_tool"](steam, payload, dxmt, dozen=other == run, boot_file=boot)
        subprocess.run([failed, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
        subprocess.run([other, "run"], env=env, check=True)
        file.write_bytes(data)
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
