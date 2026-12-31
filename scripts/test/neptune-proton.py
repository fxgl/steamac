#!/usr/bin/env python3
"""Exercise the D3DMetal tool against a disposable Proton install and prefix."""
import os
import runpy
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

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
    for arch in ("x86_64-windows", "i386-windows"):
        (payload / arch).mkdir(parents=True)
        for dll in (*stage["OVERLAYS"], *stage["DRIVER"], "nptunix.dll"):
            (payload / arch / dll).write_text(arch + "/" + dll)
    for lib in ("DXVK", "VKD3D"):
        (stock / stage[lib].with_name("i386-windows")).mkdir()
    (payload / "aarch64-unix").mkdir()
    (payload / "aarch64-unix/nptunix.so").write_text("transport")
    (payload / "register.bat").write_text("reg add")
    assert set(stage["payload_files"](payload)) == {f for f in payload.rglob("*") if f.is_file()}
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
    *";d3d9,d3d10,d3d10_1,d3d10core,d3d11,dxgi,d3d12,vulkan-1=n;"*) ;;
    *";d3d10core=;"*) test -z "${STEAMAC_DOZEN_HWND:-}" ;;
    *) exit 1 ;;
esac
CURRENT_PREFIX_VERSION="11.0-100"
p=$STEAM_COMPAT_DATA_PATH
case "$1" in
    run|waitforexitandrun) test "${STEAMAC_GPTK_RUN:-}" = 1 ;;
    *) test -z "${STEAMAC_GPTK_RUN:-}" ;;
esac
s=$p/pfx/drive_c/windows/system32
if [ "$(cat "$p/version" 2>/dev/null)" != "$CURRENT_PREFIX_VERSION" ]; then
    mkdir -p "$s" "$s/../syswow64"
    rm -f "$s/nptunix.dll"
    echo "$CURRENT_PREFIX_VERSION" > "$p/version"
fi
echo "$1" >> "$p/calls"
if [ -n "${CAPTURE_ARGS:-}" ] && [ "$1" = waitforexitandrun ]; then
    printf '%s\0' "$@" > "$CAPTURE_ARGS"
fi
if [ "$1" = runinprefix ] && [ -n "${FAIL_REGISTER:-}" ]; then
    exit 42
fi
if [ "$1" != getcompatpath ]; then
    if [ "${STEAMAC_DOZEN_HWND:-}" != 1 ]; then
        cmp "$s/nptunix.dll" "$(dirname "$0")/transport/x86_64-windows/nptunix.dll"
        exit
    fi
    test -s "$s/register-dozen.bat"
    test -s "$s/steamac-gptk.dll"
    test -s "$s/../syswow64/steamac-gptk.dll"
fi
""")
    proton.chmod(0o755)
    boot = steam / "boot_id"
    boot.write_text(str(uuid.uuid4()))
    tools = steam / "compatibilitytools.d"
    old = tools / "steamac-dozen-test"
    old.mkdir(parents=True)
    (old / stage["MARKER"]).touch()
    legacy = old / "compatibilitytool.vdf"
    legacy.write_text("previous")
    stage["stage_tool"](steam, payload, dxmt, scratch_root=Path(tmp), boot_file=boot)
    assert legacy.is_file()
    bundle = stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    manifest = bundle / "compatibilitytool.vdf"
    assert list(tools.glob("*/compatibilitytool.vdf")) == [manifest]
    assert 'steamac_d3dmetal_test' in manifest.read_text()
    assert 'Game Porting Toolkit (GPTK)' in manifest.read_text()
    assert legacy.with_suffix(".vdf.disabled").read_text() == "previous"
    unmanaged = tools / "steamac-dozen32-test"
    unmanaged.mkdir()
    (unmanaged / "compatibilitytool.vdf").touch()
    stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    assert (unmanaged / "compatibilitytool.vdf").is_file()

    run = bundle / "tool/run"
    env = dict(os.environ, STEAM_COMPAT_DATA_PATH=str(steam / "game"), WINEDLLOVERRIDES="mscoree,mshtml=",
               STEAMAC_GPTK_RUN="1")
    work = steam / "game-steamac-d3dmetal"
    launcher = steam / "steamapps/common/BeamNG.drive/BeamNG.drive.exe"
    x64 = launcher.parent / "Bin64/BeamNG.drive.x64.exe"
    x64.parent.mkdir(parents=True)
    launcher.touch()
    x64.touch()

    def check_beamng(expected, *args, appid="284160", exe=launcher):
        capture = steam / "args"
        capture.unlink(missing_ok=True)
        variables = dict(env, SteamAppId=appid, CAPTURE_ARGS=str(capture),
                         STEAM_COMPAT_DATA_PATH=str(steam / "beam-test"))
        subprocess.run([run, "waitforexitandrun", exe, *args], env=variables, check=True)
        assert capture.read_bytes().split(b"\0") == [
            b"waitforexitandrun", os.fsencode(expected), *map(os.fsencode, args), b""]

    check_beamng(launcher, "-gfx", "dx11")  # Extended tool.
    for version in (None, "11.0-100", "10.0-1"):
        if version:
            (work / "version").write_text(version)
        subprocess.run([run, "run"], env=env, check=True)
        for arch, folder in (("i386-windows", "syswow64"), ("x86_64-windows", "system32")):
            windows = work / "pfx/drive_c/windows" / folder
            for dll in ("nptunix.dll", *stage["DRIVER"]):
                assert (windows / dll).read_text() == arch + "/" + dll
            pe = "aarch64-windows" if folder == "system32" else arch
            for dll in stage["OVERLAYS"]:
                lib = stage["VKD3D"] if dll == "d3d12.dll" else stage["DXVK"]
                assert (bundle / "tool" / lib.with_name(pe) / dll).read_text() == arch + "/" + dll
    assert (work / "calls").read_text().splitlines() == [
        "getcompatpath", "runinprefix", "run", "run", "getcompatpath", "runinprefix", "run"
    ]
    # Proton can finish the upgrade before driver registration fails.
    (work / "version").write_text("10.0-1")
    failed = subprocess.run([run, "run"], env=dict(env, FAIL_REGISTER="1"))
    assert failed.returncode == 42
    subprocess.run([run, "run"], env=env, check=True)
    assert (work / "calls").read_text().splitlines()[-4:] == [
        "getcompatpath", "runinprefix", "runinprefix", "run"
    ]
    assert (stock / "transport/x86_64-windows/nptunix.dll").read_text() == "stock"
    assert (stock / "run").read_text() == "stock"
    for dll in stage["OVERLAYS"].values():
        assert (stock / dll).read_text() == "stock"

    # An unchanged launch shouldn't read both architectures' driver files.
    windows = work / "pfx/drive_c/windows"
    stamp = work / ".gptk-checked-system32"
    checked = stamp.stat().st_ino
    subprocess.run([run, "run"], env=env, check=True)
    assert stamp.stat().st_ino == checked

    # The fast path must invalidate on deletion, updates to either side and
    # symlinks to stock files. Preserve mtime to exercise the ctime check.
    driver = windows / "system32/vulkan_dzn.dll"
    previous_time = driver.stat().st_mtime_ns
    driver.write_bytes(b"X" * driver.stat().st_size)
    os.utime(driver, ns=(previous_time, previous_time))
    carrier = windows / "syswow64/nptunix.dll"
    carrier.unlink()
    link = windows / "syswow64/d3d10.dll"
    link.unlink()
    link.symlink_to(stock / "run")
    subprocess.run([run, "run"], env=env, check=True)
    assert driver.read_text() == "x86_64-windows/vulkan_dzn.dll"
    assert carrier.read_text() == "i386-windows/nptunix.dll"
    assert not link.is_symlink() and link.read_text() == "i386-windows/d3d10.dll"
    assert (stock / "run").read_text() == "stock"
    (bundle / "tool/driver/x86_64-windows/vulkan_dzn.dll").write_text("updated")
    subprocess.run([run, "run"], env=env, check=True)
    assert driver.read_text() == "updated"

    # Reuse old saves. When both prefixes exist the direct one takes precedence.
    previous = steam / "game-steamac-dozen"
    work.rename(previous)
    subprocess.run([run, "run"], env=env, check=True)
    assert not work.exists()
    before = (previous / "calls").read_bytes()
    work.mkdir()
    subprocess.run([run, "run"], env=env, check=True)
    assert (previous / "calls").read_bytes() == before

    # A stale or incomplete boot must never use a stale renderer.
    boot.write_text(str(uuid.uuid4()))
    missing = payload / "i386-windows/DXIL.dll"
    missing.unlink()
    try:
        stage["stage_tool"](steam, payload, dxmt, boot_file=boot)
    except FileNotFoundError as error:
        assert Path(error.filename) == missing
    else:
        raise AssertionError("accepted a partial payload")
    subprocess.run([run, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)
    boot.unlink()
    subprocess.run([run, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)

    direct = Path(tmp) / "direct"
    for file in stage["payload_files"](direct, unified=False):
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(file.relative_to(direct).as_posix())
    env["STEAM_COMPAT_DATA_PATH"] = str(steam / "direct")
    # A normal Steam start stages only direct D3DMetal, and only for the exact flag.
    boot.write_text(str(uuid.uuid4()))
    cmdline = steam / "cmdline"
    boot_env = dict(env, STEAMAC_CMDLINE=str(cmdline), STEAMAC_STEAM_ROOT=str(steam),
                    STEAMAC_BOOT_ID_FILE=str(boot), STEAMAC_NEPTUNE_DIR=str(direct))

    def boot_stage(cmdline_text):
        cmdline.write_text(cmdline_text)
        return subprocess.run([sys.executable, helper, "--boot"], env=boot_env, capture_output=True, text=True)

    def stock_only(entry):
        subprocess.run([entry, "stock", env["STEAM_COMPAT_DATA_PATH"]], env=env, check=True)

    for value in ("rootwait", "steamac.gptk=0", "steamac.gptk=10", "xsteamac.gptk=1",
                  'systemd.run="echo steamac.gptk=1 hello"'):
        boot_stage(value).check_returncode()
        stock_only(run)
    boot_stage("rootwait steamac.gptk=1 quiet").check_returncode()
    # A direct boot must not shadow an older save with a fresh GPTK prefix.
    for suffix in ("dozen", "dozen32"):
        legacy = steam / f"{suffix}-steamac-{suffix}"
        legacy.mkdir()
        subprocess.run([run, "run"], env=dict(env, STEAM_COMPAT_DATA_PATH=str(steam / suffix)), check=True)
        assert not (steam / f"{suffix}-steamac-d3dmetal").exists()
        assert (legacy / "calls").read_text().splitlines()[-1] == "run"

    prefix = steam / "direct-steamac-d3dmetal"
    for version, verb in ((None, "run"), ("11.0-100", "waitforexitandrun"), ("10.0-1", "run")):
        if version:
            (prefix / "version").write_text(version)
        subprocess.run([run, verb], env=env, check=True)
    subprocess.run([run, "runinprefix", "winecfg.exe"], env=env, check=True)
    assert (prefix / "calls").read_text().splitlines() == [
        "getcompatpath", "run", "waitforexitandrun", "getcompatpath", "run", "runinprefix"
    ]
    assert not (prefix / "pfx/drive_c/windows/system32/vulkan_dzn.dll").exists()
    assert (bundle / "tool" / stage["DXVK"] / "d3d11.dll").read_text() == "x86_64-windows/d3d11.dll"
    assert not (bundle / "tool/driver").exists()
    check_beamng(x64, "-gfx", "dx11", "-userpath", "path with spaces", "")
    check_beamng(x64, "-level", "gridmap_v2", "-gfx", "d3d12")
    check_beamng(launcher)
    check_beamng(launcher, "-gfx", "dx11", "-gfx", "vk")
    check_beamng(launcher, "-gfx", "dx11", appid="123")
    check_beamng(x64, "-gfx", "dx11", exe=x64)
    x64.unlink()
    check_beamng(launcher, "-gfx", "d3d12")

    # Even a failed update within this boot must leave the saved selection usable on stock.
    missing = direct / "aarch64-unix/nptunix.so"
    missing.rename(missing.with_suffix(".bak"))
    failure = boot_stage("steamac.gptk=1")
    assert failure.returncode and str(missing) in failure.stderr
    stock_only(run)
    missing.with_suffix(".bak").rename(missing)
    boot_stage("steamac.gptk=1").check_returncode()
    subprocess.run([run, "run"], env=env, check=True)

    # A Proton that resolves symlinks would load the stock DLLs through our tool.
    proton.write_text("unsupported Proton")
    try:
        stage["stage_tool"](steam, payload, dxmt)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted an incompatible Proton")
