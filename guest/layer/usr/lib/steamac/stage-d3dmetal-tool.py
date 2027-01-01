#!/usr/bin/python3
"""Stage an opt-in GPTK Proton tool without editing the game or stock Proton."""

import os
import runpy
import shlex
import shutil
import sys
import tempfile
import uuid
from pathlib import Path

TOOL = "steamac_d3dmetal_test"
DIRECTORY = "steamac-d3dmetal-test"
PROTON = "Proton 11.0 (ARM64)"
SOURCE = "/usr/lib/steamac/steam-dxmt-tool"
BOOT_FILE = Path("/proc/sys/kernel/random/boot_id")
MARKER = ".steamac-d3dmetal-test"
READY = ".steamac-d3dmetal-ready"
DXVK = Path("files/lib/wine/dxvk/aarch64-windows")
VKD3D = Path("files/lib/wine/vkd3d-proton/aarch64-windows")
# Proton copies API providers from its own directories when it prepares a prefix.
OVERLAYS = {
    **{dll: DXVK / dll for dll in ("d3d9.dll", "d3d10core.dll", "d3d11.dll", "dxgi.dll")},
    "d3d12.dll": VKD3D / "d3d12.dll",
}
DRIVER = ("steamac-gptk.dll", "vulkan-1.dll", "vulkan_dzn.dll", "DXIL.dll", "dzn_icd.json",
          "d3d10.dll", "d3d10_1.dll", "gptk-dxgi.dll", "gptk-d3d11.dll")

DIRECT = ("d3d11.dll", "dxgi.dll", "d3d12.dll")
# DIRECT only forwards to these, by the architecture of the process (guest/neptune/build.sh).
CLIENTS = (*(Path("x86_64-windows") / f"npt-x64-{dll}" for dll in DIRECT),
           *(Path("aarch64-windows") / f"npt-arm64-{dll}" for dll in DIRECT))

RUN = r"""#!/bin/sh
set -eu
here=${0%/*}
unset STEAMAC_GPTK_RUN
# Steam may still have the tool selected after a failed stage or an opt-out.
if [ ! -f "$here/@READY@" ] || [ "$(cat @BOOT_FILE@ 2>/dev/null)" != "@BOOT_ID@" ]; then
    exec @STOCK@ "$@"
fi
# Preserve existing saves. Prefer the original direct prefix when both exist.
base=${STEAM_COMPAT_DATA_PATH:?}
export STEAM_COMPAT_DATA_PATH="$base-steamac-d3dmetal"
for old in "$base-steamac-dozen" "$base-steamac-dozen32"; do
    if [ ! -d "$STEAM_COMPAT_DATA_PATH" ] && [ -d "$old" ]; then
        export STEAM_COMPAT_DATA_PATH="$old"
    fi
done
if [ -d "$here/driver" ]; then
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}d3d9,d3d10,d3d10_1,d3d10core,d3d11,dxgi,d3d12,vulkan-1=n;nptunix=b;winevulkan,dxcore="
    export STEAMAC_DOZEN_HWND=1
else
    # DXVK's d3d10core imports D3D11CoreCreateDevice, which Neptune doesn't export.
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}d3d11,dxgi,d3d12=n;d3d10core=;nptunix,nptunix-arm64=b"
fi
export WINEDLLPATH="$here/transport${WINEDLLPATH:+:$WINEDLLPATH}"
system32=$STEAM_COMPAT_DATA_PATH/pfx/drive_c/windows/system32
mkdir -p "$STEAM_COMPAT_DATA_PATH"
# Proton can remove untracked DLLs when rebuilding a prefix after an update.
marker=$STEAM_COMPAT_DATA_PATH/.dozen-registered
refresh=0
want=$(grep -m1 '^CURRENT_PREFIX_VERSION=' "$here/proton" | cut -d'"' -f2)
have=$(cat "$STEAM_COMPAT_DATA_PATH/version" 2>/dev/null || :)
if [ ! -d "$system32" ] || [ -z "$want" ] || [ "$have" != "$want" ]; then
    # Proton updates the version before registration. Retry after an interrupted upgrade.
    rm -f "$marker"
    "$here/proton" getcompatpath / >/dev/null
    refresh=1
fi
# Repeated Proton verbs normally see identical DLLs. Check both sides in one
# metadata pass. A missing file, symlink or changed inode time forces a recheck.
driver_current() {
    for src in "$@"; do
        set -- "$@" "$dest/${src##*/}"
    done
    changed=$(find "$@" -prune \
        \( ! -type f -o -cnewer "$stamp" -o -newer "$stamp" \) -print 2>/dev/null) || return 1
    [ -z "$changed" ]
}
install_driver() {
    dest=$1
    shift
    stamp=$STEAM_COMPAT_DATA_PATH/.gptk-checked-${dest##*/}
    if [ "$refresh" = 0 ] && [ -f "$stamp" ] && driver_current "$@"; then
        return 0
    fi
    for src in "$@"; do
        target=$dest/${src##*/}
        if [ -L "$target" ] || ! cmp -s "$src" "$target"; then
            entry=$(mktemp "$dest/.steamac.XXXXXX")
            install -m 644 "$src" "$entry"
            mv -f "$entry" "$target"
        fi
    done
    mv -f "$(mktemp "$stamp.XXXXXX")" "$stamp"
}
if [ -d "$here/driver" ]; then
    install_driver "$system32" "$here/driver/x86_64-windows/"* "$here/transport/x86_64-windows/nptunix.dll"
    install_driver "${system32%/*}/syswow64" "$here/driver/i386-windows/"* "$here/transport/i386-windows/nptunix.dll"
    # The Windows loader can ignore VK_DRIVER_FILES for elevated Wine processes.
    if ! cmp -s "$system32/register-dozen.bat" "$marker"; then
        "$here/proton" runinprefix cmd.exe /d /c C:\\windows\\system32\\register-dozen.bat
        cp "$system32/register-dozen.bat" "$marker"
    fi
else
    install_driver "$system32" "$here/clients/"* "$here/transport/x86_64-windows/nptunix.dll" \
        "$here/transport/aarch64-windows/nptunix-arm64.dll"
fi
# Prefix setup can start Wine too. Only mark the game launch for the progress agent.
case "${1:-}" in
    run|waitforexitandrun) export STEAMAC_GPTK_RUN=1 ;;
esac
exec "$here/proton" "$@"
"""


def payload_files(payload, *, unified=True, probes=False):
    """Files required before booting a VM on the user's disk."""
    if not unified:
        for bridge in ("nptunix", "nptunix-arm64"):
            yield payload / "aarch64-unix" / f"{bridge}.so"
            yield payload / "aarch64-windows" / f"{bridge}.dll"
        yield payload / "x86_64-windows/nptunix.dll"
        for name in DIRECT:
            yield payload / "aarch64-windows" / name
        for path in CLIENTS:
            yield payload / path
        return
    yield payload / "register.bat"
    yield payload / "aarch64-unix/nptunix.so"
    for arch in ("i386-windows", "x86_64-windows"):
        for name in (*OVERLAYS, *DRIVER, "nptunix.dll"):
            yield payload / arch / name
        if probes:
            for probe in ("probe.exe", "graphics-tests.exe", "d3d9.exe", "d3d11.exe"):
                yield payload / arch / probe
    if probes:
        for api in ("d3d10", "d3d12"):
            yield payload / f"{api}.exe"


def stage_tool(steam, payload, dxmt, *, unified=True, scratch_root=None,
               boot_file=BOOT_FILE):
    destination = (scratch_root / "bundle" if scratch_root is not None
                   else steam / "compatibilitytools.d" / DIRECTORY)
    if destination.is_symlink() or (destination.exists() and not (destination / MARKER).is_file()):
        raise ValueError(f"refusing to replace an unmanaged tool at {destination}")
    # Disarm the saved tool before staging, including on a Steam restart in this boot.
    (destination / "tool" / READY).unlink(missing_ok=True)

    stock = (steam / "steamapps/common" / PROTON).resolve()
    # The tool relies on Proton resolving DLLs relative to the staged entry point.
    if dxmt["ARGV0_BASE"] not in (stock / "proton").read_text():
        raise ValueError(f"Proton does not take its directory from argv[0]: {stock}")
    command = dxmt["COMMANDLINE"]
    manifest = (stock / "toolmanifest.vdf").read_text()
    if manifest.count(command) != 1 or not (stock / "files/bin-arm64/wine").is_file():
        raise ValueError("unsupported SteamOS Proton 11 layout")

    name = "Game Porting Toolkit (GPTK)" if unified else "SteamMac D3DMetal"
    arch = "x86_64-windows" if unified else "aarch64-windows"
    overlays = {OVERLAYS[dll]: payload / arch / dll for dll in (OVERLAYS if unified else DIRECT)}
    if unified:
        for target in list(overlays):
            overlays[target.parent.with_name("i386-windows") / target.name] = payload / "i386-windows" / target.name
    destination.parent.mkdir(parents=True, exist_ok=True)
    private_dirs = {parent for path in overlays for parent in path.parents}
    private_files = dxmt["SKIP"] | {"run", "transport", "driver", "clients", READY}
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
        if unified:
            carriers.append("i386-windows")
            for arch in ("x86_64-windows", "i386-windows"):
                driver = tool / "driver" / arch
                driver.mkdir(parents=True)
                for dll in DRIVER:
                    shutil.copyfile(payload / arch / dll, driver / dll)
            register = tool / "driver/x86_64-windows/register-dozen.bat"
            with register.open("w", newline="\r\n") as batch:
                batch.write((payload / "register.bat").read_text())
        else:
            (tool / "clients").mkdir()
            for path in CLIENTS:
                shutil.copyfile(payload / path, tool / "clients" / path.name)
        for arch in carriers:
            suffix = "so" if arch == "aarch64-unix" else "dll"
            source = "x86_64-windows" if unified and arch == "aarch64-windows" else arch
            (tool / "transport" / arch).mkdir(parents=True, exist_ok=True)
            bridges = ("nptunix",) if unified or arch == "x86_64-windows" else ("nptunix", "nptunix-arm64")
            for bridge in bridges:
                dll = f"{bridge}.{suffix}"
                shutil.copyfile(payload / source / dll, tool / "transport" / arch / dll)
        dxmt["apply_fixups"](stock, tool)

        launcher = tool / "run"
        boot_id = uuid.UUID(boot_file.read_text().strip())
        launcher.write_text(RUN.replace("@BOOT_ID@", str(boot_id))
                            .replace("@READY@", READY).replace("@BOOT_FILE@", shlex.quote(str(boot_file)))
                            .replace("@STOCK@", shlex.quote(str(stock / "proton"))))
        launcher.chmod(0o755)
        (tool / "toolmanifest.vdf").write_text(manifest.replace(command, '"/run %verb%"'))
        (bundle / "compatibilitytool.vdf").write_text(
            '"compatibilitytools" { "compat_tools" { "' + TOOL + '" {\n'
            '"install_path" "tool"\n"display_name" "' + name + '"\n'
            '"from_oslist" "windows"\n"to_oslist" "linux"\n} } }\n'
        )
        (bundle / MARKER).touch()
        (tool / READY).write_text(str(boot_id) + "\n")
        previous = scratch / "previous"
        if destination.exists():
            destination.rename(previous)
        try:
            bundle.rename(destination)
        except OSError:
            if previous.exists():
                previous.rename(destination)
            raise
    # Retire only our old menu entries after the complete replacement is live.
    # Leave their prefixes and files intact, including any unmanaged lookalikes.
    if unified and scratch_root is None:
        for old, marker in (("steamac-dozen-test", MARKER), ("steamac-dozen32-test", ".steamac-dozen32-test")):
            legacy = destination.parent / old
            manifest = legacy / "compatibilitytool.vdf"
            if legacy.is_symlink() or not (legacy / marker).is_file() or manifest.is_symlink():
                continue
            if manifest.is_file():
                manifest.rename(legacy / "compatibilitytool.vdf.disabled")
    return destination


def main(args):
    steam = Path.home() / ".local/share/Steam"
    if args in (["--boot"], ["--boot-tool"]):
        cmdline = Path(os.environ.get("STEAMAC_CMDLINE", "/proc/cmdline"))
        authorized = "steamac.gptk=1" in shlex.split(cmdline.read_text())
        steam = Path(os.environ.get("STEAMAC_STEAM_ROOT", steam))
        boot_file = Path(os.environ.get("STEAMAC_BOOT_ID_FILE", BOOT_FILE))
        if args == ["--boot-tool"]:
            bundle = steam / "compatibilitytools.d" / DIRECTORY
            tool = bundle / "tool"
            ready = tool / READY
            if (authorized and not bundle.is_symlink() and (bundle / MARKER).is_file()
                    and (bundle / "compatibilitytool.vdf").is_file() and (tool / "toolmanifest.vdf").is_file()
                    and (tool / "run").is_file() and (tool / "proton").is_file()
                    and ready.is_file() and ready.read_text().strip() == str(uuid.UUID(boot_file.read_text().strip()))):
                print(TOOL)
            return
        if authorized:
            here = Path(__file__).resolve().parent
            payload = Path(os.environ.get("STEAMAC_NEPTUNE_DIR", here / "neptune-payload"))
            tool = stage_tool(steam, payload, runpy.run_path(here / "steam-dxmt-tool"), unified=False, boot_file=boot_file)
            print(f"Staged D3DMetal Proton tool {tool}")
        return
    if len(args) not in (1, 2, 3) or (len(args) > 1 and args[1] != "--gptk"):
        raise SystemExit("usage: stage-d3dmetal-tool.py --boot | --boot-tool | PAYLOAD [--gptk [SCRATCH]]")
    scratch = Path(args[2]) if len(args) == 3 else None
    print(stage_tool(steam, Path(args[0]), runpy.run_path(SOURCE),
                     unified=len(args) > 1, scratch_root=scratch))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f"stage-d3dmetal-tool: {error}")
