#!/usr/bin/python3
"""Stage an opt-in D3DMetal Proton tool without editing the game or stock Proton."""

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
MARKER = ".steamac-d3dmetal-test"
DXVK = Path("files/lib/wine/dxvk/aarch64-windows")
VKD3D = Path("files/lib/wine/vkd3d-proton/aarch64-windows")
OVERLAYS = {
    "d3d11.dll": DXVK / "d3d11.dll",
    "dxgi.dll": DXVK / "dxgi.dll",
    "d3d12.dll": VKD3D / "d3d12.dll",
}

RUN = """#!/bin/sh
set -eu
here=${0%/*}
# A previous boot's tool may still be selected in Steam even if staging failed.
if [ "$(cat @BOOT_FILE@ 2>/dev/null)" != "@BOOT_ID@" ]; then
    exec @STOCK@ "$@"
fi
export STEAM_COMPAT_DATA_PATH="${STEAM_COMPAT_DATA_PATH:?}-steamac-d3dmetal"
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
fi
if ! cmp -s "$here/transport/x86_64-windows/nptunix.dll" "$system32/nptunix.dll"; then
    entry=$(mktemp "$system32/.nptunix.XXXXXX")
    install -m 644 "$here/transport/x86_64-windows/nptunix.dll" "$entry"
    mv -f "$entry" "$system32/nptunix.dll"
fi
exec "$here/proton" "$@"
"""


def stage_tool(steam, payload, dxmt, *, boot_file=Path("/proc/sys/kernel/random/boot_id")):
    stock = (steam / "steamapps/common" / PROTON).resolve()
    # Both tools rely on Proton resolving DLLs relative to the staged entry point.
    if dxmt["ARGV0_BASE"] not in (stock / "proton").read_text():
        raise ValueError(f"Proton does not take its directory from argv[0]: {stock}")
    command = dxmt["COMMANDLINE"]
    manifest = (stock / "toolmanifest.vdf").read_text()
    if manifest.count(command) != 1 or not (stock / "files/bin-arm64/wine").is_file():
        raise ValueError("unsupported SteamOS Proton 11 layout")

    destination = steam / "compatibilitytools.d" / "steamac-d3dmetal-test"
    if destination.is_symlink() or (destination.exists() and not (destination / MARKER).is_file()):
        raise ValueError(f"refusing to replace an unmanaged tool at {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    private_dirs = {parent for path in OVERLAYS.values() for parent in path.parents}
    private_files = dxmt["SKIP"] | {"run", "transport"}
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".d3dmetal-stage-") as folder:
        scratch = Path(folder)
        bundle = scratch / "bundle"
        tool = bundle / "tool"
        bundle.mkdir()
        for relative in sorted(private_dirs, key=lambda path: (len(path.parts), path)):
            (tool / relative).mkdir()
            for entry in (stock / relative).iterdir():
                if relative / entry.name in private_dirs or relative / entry.name in OVERLAYS.values():
                    continue
                if relative == Path(".") and entry.name in private_files:
                    continue
                (tool / relative / entry.name).symlink_to(entry)

        for dll, target in OVERLAYS.items():
            shutil.copyfile(payload / "x86_64-windows" / dll, tool / target)
        for arch, dll in (("x86_64-windows", "nptunix.dll"), ("aarch64-windows", "nptunix.dll"),
                          ("aarch64-unix", "nptunix.so")):
            target = tool / "transport" / arch / dll
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(payload / arch / dll, target)
        dxmt["apply_fixups"](stock, tool)

        launcher = tool / "run"
        boot_id = uuid.UUID(boot_file.read_text().strip())
        launcher.write_text(RUN.replace("@BOOT_ID@", str(boot_id))
                            .replace("@BOOT_FILE@", shlex.quote(str(boot_file)))
                            .replace("@STOCK@", shlex.quote(str(stock / "proton"))))
        launcher.chmod(0o755)
        (tool / "toolmanifest.vdf").write_text(manifest.replace(command, '"/run %verb%"'))
        (bundle / "compatibilitytool.vdf").write_text(
            '"compatibilitytools" { "compat_tools" { "' + TOOL + '" {\n'
            '"install_path" "tool"\n"display_name" "SteamMac D3DMetal"\n'
            '"from_oslist" "windows"\n"to_oslist" "linux"\n} } }\n'
        )
        (bundle / MARKER).touch()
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


if __name__ == "__main__":
    steam = Path.home() / ".local/share/Steam"
    print(stage_tool(steam, Path(sys.argv[1]), runpy.run_path(SOURCE)))
