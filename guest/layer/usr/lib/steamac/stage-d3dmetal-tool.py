#!/usr/bin/python3
"""Stage an opt-in D3DMetal Proton tool without editing the game or stock Proton."""

import os
from pathlib import Path
import runpy
import shlex
import shutil
import sys
import tempfile
import uuid


TOOL = "steamac_d3dmetal_test"
PROTON = "Proton 11.0 (ARM64)"
SOURCE = "/usr/lib/steamac/steam-dxmt-tool"
BOOT_FILE = Path("/proc/sys/kernel/random/boot_id")
MARKER = ".steamac-d3dmetal-test"
READY = ".steamac-d3dmetal-ready"
DXVK = Path("files/lib/wine/dxvk/aarch64-windows")
VKD3D = Path("files/lib/wine/vkd3d-proton/aarch64-windows")
OVERLAYS = {
    "d3d11.dll": DXVK / "d3d11.dll",
    "dxgi.dll": DXVK / "dxgi.dll",
    "d3d12.dll": VKD3D / "d3d12.dll",
}

RUN = r"""#!/bin/sh
set -eu
here=${0%/*}
unset STEAMAC_GPTK_RUN
# Steam may still have the tool selected after a failed stage or an opt-out.
if [ ! -f "$here/@READY@" ] || [ "$(cat @BOOT_FILE@ 2>/dev/null)" != "@BOOT_ID@" ]; then
    exec @STOCK@ "$@"
fi
export STEAM_COMPAT_DATA_PATH="${STEAM_COMPAT_DATA_PATH:?}-steamac-@MODE@"
export WINEDLLPATH="$here/transport${WINEDLLPATH:+:$WINEDLLPATH}"
# DXVK's d3d10core imports D3D11CoreCreateDevice, which Neptune doesn't export.
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}d3d11,dxgi,d3d12=n;d3d10core=;nptunix=b"
system32=$STEAM_COMPAT_DATA_PATH/pfx/drive_c/windows/system32
mkdir -p "$STEAM_COMPAT_DATA_PATH"
# Proton can remove untracked DLLs when rebuilding a prefix after an update.
want=$(grep -m1 '^CURRENT_PREFIX_VERSION=' "$here/proton" | cut -d'"' -f2)
have=$(cat "$STEAM_COMPAT_DATA_PATH/version" 2>/dev/null || :)
if [ ! -d "$system32" ] || [ -z "$want" ] || [ "$have" != "$want" ]; then
    "$here/proton" getcompatpath / >/dev/null
    refresh=1
fi
install_driver() {
    dest=$1
    shift
    for src in "$@"; do
        target=$dest/${src##*/}
        if ! cmp -s "$src" "$target"; then
            entry=$(mktemp "$dest/.steamac.XXXXXX")
            install -m 644 "$src" "$entry"
            mv -f "$entry" "$target"
        fi
    done
}
install_driver "$system32" "$here/transport/x86_64-windows/nptunix.dll"
if [ -d "$here/dozen" ]; then
    install_driver "$system32" "$here/dozen/x86_64-windows/"*
    install_driver "${system32%/*}/syswow64" "$here/dozen/i386-windows/"* "$here/transport/i386-windows/nptunix.dll"
    export STEAMAC_DOZEN_HWND=1
    export WINEDLLOVERRIDES="$WINEDLLOVERRIDES;d3d9,vulkan-1=n;winevulkan,dxcore="
    # The Windows loader can ignore VK_DRIVER_FILES for elevated Wine processes.
    marker=$STEAM_COMPAT_DATA_PATH/.dozen-registered
    if [ "${refresh:-0}" = 1 ] || ! cmp -s "$system32/register-dozen.bat" "$marker"; then
        "$here/proton" runinprefix cmd.exe /d /c C:\\windows\\system32\\register-dozen.bat
        cp "$system32/register-dozen.bat" "$marker"
    fi
fi
# getcompatpath can itself start Wine. Only the final direct game launch
# inherits this marker; the progress agent also checks Wine's active prefix.
case "@MODE@:${1:-}" in
    d3dmetal:run|d3dmetal:waitforexitandrun) export STEAMAC_GPTK_RUN=1 ;;
esac
exec "$here/proton" "$@"
"""


def stage_tool(steam, payload, dxmt, *, dozen=False, scratch_root=None,
               boot_file=BOOT_FILE):
    mode = "dozen" if dozen else "d3dmetal"
    destination = (scratch_root / "bundle" if scratch_root is not None
                   else steam / "compatibilitytools.d" / f"steamac-{mode}-test")
    if destination.is_symlink() or (destination.exists() and not (destination / MARKER).is_file()):
        raise ValueError(f"refusing to replace an unmanaged tool at {destination}")
    # Disarm the saved tool before staging, including on a Steam restart in this boot.
    (destination / "tool" / READY).unlink(missing_ok=True)

    stock = (steam / "steamapps/common" / PROTON).resolve()
    # Both tools rely on Proton resolving DLLs relative to the staged entry point.
    if dxmt["ARGV0_BASE"] not in (stock / "proton").read_text():
        raise ValueError(f"Proton does not take its directory from argv[0]: {stock}")
    command = dxmt["COMMANDLINE"]
    manifest = (stock / "toolmanifest.vdf").read_text()
    if manifest.count(command) != 1 or not (stock / "files/bin-arm64/wine").is_file():
        raise ValueError("unsupported SteamOS Proton 11 layout")

    tool_id = TOOL + "_dozen" if dozen else TOOL
    name = "SteamMac D3DMetal (Dozen)" if dozen else "SteamMac D3DMetal"
    overlays = {target: payload / "x86_64-windows" / dll for dll, target in OVERLAYS.items()}
    if dozen:
        # Proton copies these by API. D3D11/12 stay on Neptune even with Dozen installed.
        overlays[DXVK / "d3d9.dll"] = payload / "x86_64-windows/d3d9.dll"
        for target in list(overlays):
            overlays[target.parent.with_name("i386-windows") / target.name] = payload / "i386-windows" / target.name
    destination.parent.mkdir(parents=True, exist_ok=True)
    private_dirs = {parent for path in overlays for parent in path.parents}
    private_files = dxmt["SKIP"] | {"run", "transport", "dozen", READY}
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".d3dmetal-stage-") as folder:
        scratch = Path(folder)
        bundle = scratch / "bundle"
        tool = bundle / "tool"
        bundle.mkdir()
        for relative in sorted(private_dirs, key=lambda path: (len(path.parts), path)):
            (tool / relative).mkdir()
            for entry in (stock / relative).iterdir():
                if relative / entry.name in private_dirs or relative / entry.name in overlays:
                    continue
                if relative == Path(".") and entry.name in private_files:
                    continue
                (tool / relative / entry.name).symlink_to(entry)

        for target, source in overlays.items():
            shutil.copyfile(source, tool / target)
        carriers = ["x86_64-windows", "aarch64-windows", "aarch64-unix"]
        if dozen:
            carriers.append("i386-windows")
            for arch in ("x86_64-windows", "i386-windows"):
                driver = tool / "dozen" / arch
                driver.mkdir(parents=True)
                for dll in ("vulkan-1.dll", "vulkan_dzn.dll", "DXIL.dll", "dzn_icd.json"):
                    shutil.copyfile(payload / arch / dll, driver / dll)
            register = tool / "dozen/x86_64-windows/register-dozen.bat"
            with register.open("w", newline="\r\n") as batch:
                batch.write((payload / "register.bat").read_text())
        for arch in carriers:
            dll = "nptunix.so" if arch == "aarch64-unix" else "nptunix.dll"
            source = "x86_64-windows" if dozen and arch == "aarch64-windows" else arch
            target = tool / "transport" / arch / dll
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(payload / source / dll, target)
        dxmt["apply_fixups"](stock, tool)

        launcher = tool / "run"
        boot_id = uuid.UUID(boot_file.read_text().strip())
        launcher.write_text(RUN.replace("@MODE@", mode).replace("@BOOT_ID@", str(boot_id))
                            .replace("@READY@", READY).replace("@BOOT_FILE@", shlex.quote(str(boot_file)))
                            .replace("@STOCK@", shlex.quote(str(stock / "proton"))))
        launcher.chmod(0o755)
        (tool / "toolmanifest.vdf").write_text(manifest.replace(command, '"/run %verb%"'))
        (bundle / "compatibilitytool.vdf").write_text(
            '"compatibilitytools" { "compat_tools" { "' + tool_id + '" {\n'
            '"install_path" "tool"\n"display_name" "' + name + '"\n'
            '"from_oslist" "windows"\n"to_oslist" "linux"\n} } }\n'
        )
        (bundle / MARKER).touch()
        (tool / READY).touch()
        previous = scratch / "previous"
        if destination.exists():
            destination.rename(previous)
        try:
            bundle.rename(destination)
        except OSError:
            if previous.exists():
                previous.rename(destination)
            raise
    return destination


def main(args):
    steam = Path.home() / ".local/share/Steam"
    if args == ["--boot"]:
        cmdline = Path(os.environ.get("STEAMAC_CMDLINE", "/proc/cmdline"))
        if "steamac.gptk=1" not in shlex.split(cmdline.read_text()):
            return
        here = Path(__file__).resolve().parent
        steam = Path(os.environ.get("STEAMAC_STEAM_ROOT", steam))
        payload = Path(os.environ.get("STEAMAC_NEPTUNE_DIR", here / "neptune-payload"))
        boot_file = Path(os.environ.get("STEAMAC_BOOT_ID_FILE", BOOT_FILE))
        tool = stage_tool(steam, payload, runpy.run_path(here / "steam-dxmt-tool"), boot_file=boot_file)
        print(f"Staged D3DMetal Proton tool {tool}")
        return
    if len(args) not in (1, 2, 3) or (len(args) > 1 and args[1] != "--dozen"):
        raise SystemExit("usage: stage-d3dmetal-tool.py --boot | PAYLOAD [--dozen [SCRATCH]]")
    scratch = Path(args[2]) if len(args) == 3 else None
    print(stage_tool(steam, Path(args[0]), runpy.run_path(SOURCE),
                     dozen=len(args) > 1, scratch_root=scratch))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f"stage-d3dmetal-tool: {error}")
