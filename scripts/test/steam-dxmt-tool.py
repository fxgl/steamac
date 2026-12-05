#!/usr/bin/env python3
"""Thin DXMT tools (ARM64EC over Proton 11.0 ARM64, x86-64 over Proton 10.0): stock isolation, the run entry
point, architecture checks, upgrades and rollback."""
import importlib.machinery
import importlib.util
import json
from pathlib import Path
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "guest/layer/usr/lib/steamac/steam-dxmt-tool"
loader = importlib.machinery.SourceFileLoader("steam_dxmt_tool", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
tool_builder = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
loader.exec_module(tool_builder)
VARIANTS = tool_builder.VARIANTS

# Stands in for proton: records how it was started; like proton it creates the prefix, and rebuilds one of
# another prefix version (removing the files it did not track: winemetal.dll), for every verb.
PROTON = """#!/bin/sh
# g_proton = Proton(os.path.dirname(sys.argv[0]))
CURRENT_PREFIX_VERSION="10.1000-105"
printf '%s|%s|%s\\n' "$0" "$WINEDLLPATH" "$*" >> "$PROTON_CALLS"
p=$STEAM_COMPAT_DATA_PATH
if [ "$(cat "$p/version" 2>/dev/null)" != "$CURRENT_PREFIX_VERSION" ]; then
    rm -f "$p/pfx/drive_c/windows/system32/winemetal.dll"
    mkdir -p "$p/pfx/drive_c/windows/system32"
    echo "$CURRENT_PREFIX_VERSION" > "$p/version"
fi
exit 0
"""
# the other DXVK set each stock Proton carries next to its own
SECOND_ARCH = {"aarch64": "x86_64", "x86_64": "i386"}
FOREIGN_MACHINE = {"aarch64": 0x8664, "x86_64": 0xaa64}


def pe(machine):
    data = bytearray(256)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 128)
    data[64:80] = b"Wine builtin DLL"
    data[128:132] = b"PE\0\0"
    struct.pack_into("<H", data, 132, machine)
    return bytes(data)


def payload_pe(variant):
    return pe(variant.pe_machines[0])


def make_fixture(steam, payload, variant):
    """A stock Proton for the variant under steam, and the variant's DXMT files in payload."""
    source = steam / "steamapps/common" / variant.source
    arch = variant.arch
    for name in variant.required[3:] + ("version", "files/lib/wine/" + arch + "-windows/kernel32.dll",
                                        "files/share/fonts/arial.ttf", "dist.lock", "user_settings.py"):
        path = source / name
        if path.exists():
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("stock " + name)
    (source / "steampipe_fixups.json").write_text(json.dumps({"empty_dirs": [], "no_write_paths": []}))
    (source / "proton").write_text(PROTON)
    (source / "proton").chmod(0o755)
    (source / "toolmanifest.vdf").write_text('"manifest" { "commandline" "/proton %verb%" "require_tool_appid" "1" }\n')
    for dxvk_arch in (arch, SECOND_ARCH[arch]):
        directory = source / f"files/lib/wine/dxvk/{dxvk_arch}-windows"
        directory.mkdir(parents=True, exist_ok=True)
        for dll in ("d3d11", "dxgi", "d3d10core", "d3d9"):
            path = directory / (dll + ".dll")
            path.unlink(missing_ok=True)
            path.write_bytes(b"stock " + dll.encode())
            path.chmod(0o444)
    (payload / (arch + "-windows")).mkdir(parents=True, exist_ok=True)
    (payload / (arch + "-unix")).mkdir(exist_ok=True)
    for dll in tool_builder.DLLS:
        (payload / (arch + "-windows") / (dll + ".dll")).write_bytes(payload_pe(variant))
    elf = bytearray(64)
    elf[:6] = b"\x7fELF\x02\x01"
    struct.pack_into("<H", elf, 18, variant.elf_machine)
    (payload / (arch + "-unix/winemetal.so")).write_bytes(elf)
    return source


class ToolTests:
    variant = None

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.steam = self.root / "Steam"
        self.payload = self.root / "payload"
        self.source = make_fixture(self.steam, self.payload, self.variant)
        self.dest = self.steam / "compatibilitytools.d" / self.variant.directory
        self.arch = self.variant.arch

    def tearDown(self):
        self.tmp.cleanup()

    def install(self):
        return tool_builder.install(self.variant, self.source, self.payload, self.dest)

    def available(self):
        return tool_builder.available(self.variant, self.source, self.dest)

    def snapshot(self):
        return {str(f.relative_to(self.source)): f.read_bytes() for f in self.source.rglob("*") if f.is_file()}

    def run_tool(self, compatdata, *args):
        calls = self.root / "calls"
        calls.unlink(missing_ok=True)
        env = dict(os.environ, STEAM_COMPAT_DATA_PATH=str(compatdata), PROTON_CALLS=str(calls))
        env.pop("WINEDLLPATH", None)
        result = subprocess.run([str(self.dest / "tool/run"), *args], env=env, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [line.split("|") for line in calls.read_text().splitlines()]

    def test_tool_links_into_untouched_stock_proton(self):
        before = self.snapshot()
        self.assertTrue(self.install())
        tool = self.dest / "tool"
        dxvk = tool / f"files/lib/wine/dxvk/{self.arch}-windows"
        for dll in tool_builder.DXVK:
            self.assertFalse((dxvk / (dll + ".dll")).is_symlink())
            data = payload_pe(self.variant)
            self.assertEqual((dxvk / (dll + ".dll")).read_bytes(), data[:64] + bytes(16) + data[80:])
        self.assertEqual((dxvk / "d3d9.dll").readlink(), self.source / f"files/lib/wine/dxvk/{self.arch}-windows/d3d9.dll")
        self.assertEqual((tool / f"files/lib/wine/{self.arch}-unix/ntdll.so").resolve(),
                         self.source / f"files/lib/wine/{self.arch}-unix/ntdll.so")
        self.assertEqual((tool / "proton").readlink(), self.source / "proton")
        dll, so = self.variant.winemetal_files()
        self.assertEqual((tool / dll).read_bytes(), payload_pe(self.variant))
        self.assertEqual((tool / so).read_bytes(), (self.payload / f"{self.arch}-unix/winemetal.so").read_bytes())
        # the prefix's config_info records the tool's lib directory: the statistics read the graphics path from it
        self.assertTrue((tool / "files/lib/wine/.steamac-dxmt").is_file())
        self.assertIn('"/run %verb%"', (tool / "toolmanifest.vdf").read_text())
        self.assertIn('"' + self.variant.name + '"', (self.dest / "compatibilitytool.vdf").read_text())
        for name in ("steampipe_fixups.json", "dist.lock", "user_settings.py"):
            self.assertFalse((tool / name).exists() or (tool / name).is_symlink())
        # restoring Protons changed in place by older layers must leave both the stock tool and this one alone
        env = dict(os.environ, HOME=str(self.root), STEAMAC_STEAM_ROOT=str(self.steam),
                   STEAMAC_CMDLINE=str(self.root / "cmdline"), STEAMAC_COMPAT_DEFAULT="/usr/bin/true",
                   STEAMAC_DXMT_TOOL="/usr/bin/true", STEAMAC_DXMT_DIR=str(self.payload))
        for mode in ("vulkan", "dxmt"):
            (self.root / "cmdline").write_text("steamac.gfx=" + mode)
            result = subprocess.run(["bash", str(SCRIPT.with_name("steam-gfx-path"))], env=env, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(before, self.snapshot())
            self.assertFalse((dxvk / "d3d11.dll").is_symlink())
        self.assertTrue(self.available())

    def test_run_starts_proton_from_the_tool_and_replaces_an_old_winemetal_entry(self):
        self.install()
        compatdata = self.root / "compatdata/894020"
        system32 = compatdata / "pfx/drive_c/windows/system32"
        system32.mkdir(parents=True)
        (compatdata / "version").write_text("10.1000-105\n")
        other = self.root / "another tool's winemetal.dll"
        other.write_bytes(b"other winemetal")
        (system32 / "winemetal.dll").symlink_to(other)
        calls = self.run_tool(compatdata, "waitforexitandrun", "game.exe")
        tool = self.dest / "tool"
        dllpath = str(tool / self.variant.winemetal) if self.variant.dllpath else ""
        self.assertEqual(calls, [[str(tool / "proton"), dllpath, "waitforexitandrun game.exe"]])
        self.assertFalse((system32 / "winemetal.dll").is_symlink())
        self.assertEqual((system32 / "winemetal.dll").read_bytes(), payload_pe(self.variant))
        self.assertEqual(other.read_bytes(), b"other winemetal")

    def test_run_has_proton_create_a_new_prefix_first(self):
        self.install()
        compatdata = self.root / "compatdata/894020"
        calls = self.run_tool(compatdata, "waitforexitandrun", "game.exe")
        self.assertEqual([call[2] for call in calls], ["getcompatpath /", "waitforexitandrun game.exe"])
        self.assertEqual((compatdata / "pfx/drive_c/windows/system32/winemetal.dll").read_bytes(), payload_pe(self.variant))

    def test_run_lets_proton_rebuild_a_prefix_of_another_version_first(self):
        # A prefix the ARM64EC tool (Proton 11.0) made, with its winemetal entry: Proton 10.0 rebuilds
        # it, and the entry must be put in after that
        self.install()
        compatdata = self.root / "compatdata/894020"
        system32 = compatdata / "pfx/drive_c/windows/system32"
        system32.mkdir(parents=True)
        (system32 / "winemetal.dll").write_bytes(b"ARM64EC winemetal")
        (compatdata / "version").write_text("11.0-100\n")
        calls = self.run_tool(compatdata, "waitforexitandrun", "game.exe")
        self.assertEqual([call[2] for call in calls], ["getcompatpath /", "waitforexitandrun game.exe"])
        self.assertEqual((system32 / "winemetal.dll").read_bytes(), payload_pe(self.variant))
        # the next launch finds it current: proton is started once
        calls = self.run_tool(compatdata, "waitforexitandrun", "game.exe")
        self.assertEqual([call[2] for call in calls], ["waitforexitandrun game.exe"])

    def test_refuses_a_proton_that_resolves_its_directory(self):
        (self.source / "proton").write_text(PROTON.replace("os.path.dirname(sys.argv[0])", "os.path.dirname(os.path.realpath(sys.argv[0]))"))
        with self.assertRaisesRegex(ValueError, "argv"):
            self.install()
        self.assertFalse(self.dest.exists())

    def test_update_and_noop(self):
        self.install()
        marker = self.dest / tool_builder.RECEIPT
        timestamp = marker.stat().st_mtime_ns
        self.assertFalse(self.install())
        self.assertEqual(marker.stat().st_mtime_ns, timestamp)
        # a new entry in a directory the tool keeps real must appear in it
        (self.source / f"files/lib/wine/dxvk/{self.arch}-windows/d3d8.dll").write_bytes(b"stock d3d8")
        self.assertFalse(self.available())
        self.assertTrue(self.install())
        self.assertEqual((self.dest / f"tool/files/lib/wine/dxvk/{self.arch}-windows/d3d8.dll").read_bytes(), b"stock d3d8")
        self.assertFalse((self.dest / "previous").exists())
        self.assertTrue(self.available())

    def test_replaces_the_tool_of_the_previous_builder(self):
        self.install()
        receipt = self.dest / tool_builder.RECEIPT
        receipt.rename(self.dest / tool_builder.OLD_RECEIPT)
        self.assertFalse(self.available())
        self.assertTrue(self.install())
        self.assertFalse((self.dest / tool_builder.OLD_RECEIPT).exists())
        self.assertTrue(self.available())

    def test_source_removed_or_rejected_removes_only_managed_tool(self):
        for rejection in ("removed", "argv0", "required", "manifest"):
            with self.subTest(rejection=rejection):
                self.install()
                saved = self.root / "saved-proton"
                shutil.copytree(self.source, saved, symlinks=True)
                if rejection == "removed":
                    shutil.rmtree(self.source)
                elif rejection == "argv0":
                    (self.source / "proton").write_text("unsupported directory lookup")
                elif rejection == "required":
                    (self.source / self.variant.required[3]).unlink()
                else:
                    (self.source / "toolmanifest.vdf").write_text("unsupported command")
                self.assertFalse(self.available())
                env = dict(os.environ, STEAMAC_STEAM_ROOT=str(self.steam), STEAMAC_DXMT_DIR=str(self.payload))
                result = subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.dest.exists())
                self.dest.mkdir()
                (self.dest / "user-owned").write_text("keep")
                with self.assertRaises(ValueError):
                    self.install()
                self.assertEqual((self.dest / "user-owned").read_text(), "keep")
                shutil.rmtree(self.dest)
                if self.source.exists():
                    shutil.rmtree(self.source)
                saved.rename(self.source)
                self.assertTrue(self.install())
                self.assertTrue(self.available())

    def test_missing_key_link_is_unavailable_and_rebuilt(self):
        self.install()
        (self.dest / "tool/proton").unlink()
        self.assertFalse(self.available())
        self.assertTrue(self.install())
        self.assertTrue(self.available())

    def test_fixups_apply_before_stock_proton_has_run_without_writing_stock(self):
        name = "default_pfx_arm64" if self.arch == "aarch64" else "default_pfx"
        relative = f"files/share/{name}/drive_c"
        (self.source / relative).mkdir(parents=True)
        (self.source / relative / "dosdevices").symlink_to("../dosdevices")
        system32 = self.source / relative / "windows/system32"
        system32.mkdir(parents=True)
        kernel32 = Path(f"../../../../../lib/wine/{self.arch}-windows/kernel32.dll")
        (system32 / "kernel32.dll").symlink_to(kernel32)
        (self.source / f"files/share/{name}/system.reg").write_text("stock registry")
        readonly = "files/share/fonts/arial.ttf"
        (self.source / "steampipe_fixups.json").write_text(json.dumps({
            "empty_dirs": [relative + "/users/steamuser/Temp"],
            "no_write_paths": [readonly],
        }))
        before = self.snapshot()
        self.install()
        self.assertTrue((self.dest / "tool" / relative / "users/steamuser/Temp").is_dir())
        self.assertFalse((self.source / relative / "users").exists())
        self.assertEqual((self.dest / "tool" / relative / "dosdevices").readlink(), Path("../dosdevices"))
        template = self.dest / "tool/files/share" / name
        self.assertFalse((template / "drive_c/windows").is_symlink())
        walked = {str(Path(d).relative_to(template)) for d, _, _ in os.walk(template)}
        self.assertIn("drive_c/windows/system32", walked)
        self.assertEqual((template / "drive_c/windows/system32/kernel32.dll").readlink(), kernel32)
        self.assertEqual((self.dest / "tool" / readonly).stat().st_mode & 0o222, 0)
        self.assertNotEqual((self.source / readonly).stat().st_mode & 0o222, 0)
        self.assertEqual(before, self.snapshot())

    def test_rejects_wrong_architecture_without_changing_installed_tool(self):
        self.install()
        before = (self.dest / tool_builder.RECEIPT).read_bytes()
        (self.payload / f"{self.arch}-windows/d3d11.dll").write_bytes(pe(FOREIGN_MACHINE[self.arch]))
        with self.assertRaisesRegex(ValueError, "not an " + self.variant.pe_kind):
            self.install()
        self.assertEqual((self.dest / tool_builder.RECEIPT).read_bytes(), before)

    def test_refuses_unmanaged_or_running_tool(self):
        self.dest.mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, "unmanaged"):
            self.install()
        self.dest.rmdir()
        self.install()
        (self.source / "version").write_text("update")
        with patch.object(tool_builder, "in_use", return_value=True):
            with self.assertRaisesRegex(ValueError, "close games"):
                self.install()

    def test_failed_build_keeps_previous_tool(self):
        self.install()
        before = (self.dest / tool_builder.RECEIPT).read_bytes()
        (self.source / "version").write_text("update")
        with patch.object(tool_builder.shutil, "copyfile", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.install()
        self.assertEqual((self.dest / tool_builder.RECEIPT).read_bytes(), before)
        self.assertEqual(list(self.dest.parent.glob(".dxmt-tool-*")), [])


class Arm64ecToolTests(ToolTests, unittest.TestCase):
    variant = VARIANTS["arm64ec"]


class X86_64ToolTests(ToolTests, unittest.TestCase):
    variant = VARIANTS["x86_64"]

    def test_winemetal_in_the_tools_own_wine_directories(self):
        # Proton 10.0 sets WINEDLLPATH to <tool>/files/lib/vkd3d:<tool>/files/lib/wine itself
        self.assertFalse(self.variant.dllpath)
        # an older layer left its winemetal.dll in Proton 10.0's own tree
        legacy = self.source / "files/lib/wine/x86_64-windows/winemetal.dll"
        legacy.write_bytes(b"legacy winemetal")
        legacy_mark = self.source / "files/lib/wine/.steamac-dxmt"
        legacy_mark.write_text("legacy mark")
        self.install()
        wine = self.dest / "tool/files/lib/wine"
        for directory in ("x86_64-windows", "x86_64-unix"):
            self.assertFalse((wine / directory).is_symlink())
        self.assertEqual((wine / "x86_64-windows/kernel32.dll").readlink(), self.source / "files/lib/wine/x86_64-windows/kernel32.dll")
        self.assertFalse((wine / "x86_64-windows/winemetal.dll").is_symlink())
        self.assertEqual((wine / "x86_64-windows/winemetal.dll").read_bytes(), payload_pe(self.variant))
        self.assertEqual(legacy.read_bytes(), b"legacy winemetal")
        self.assertFalse((wine / ".steamac-dxmt").is_symlink())
        self.assertEqual(legacy_mark.read_text(), "legacy mark")
        # 32-bit games keep DXVK: DXMT has no i386 build
        self.assertEqual((wine / "dxvk/i386-windows").readlink(), self.source / "files/lib/wine/dxvk/i386-windows")


class MainTests(unittest.TestCase):
    def test_builds_each_tool_whose_payload_the_layer_carries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            steam, payload = root / "Steam", root / "payload"
            env = dict(os.environ, STEAMAC_STEAM_ROOT=str(steam), STEAMAC_DXMT_DIR=str(payload))

            def check(name):
                return subprocess.run([sys.executable, str(SCRIPT), "--check", name], env=env).returncode

            make_fixture(steam, payload, VARIANTS["x86_64"])
            make_fixture(steam, payload, VARIANTS["arm64ec"])
            shutil.rmtree(payload / "aarch64-unix")   # a layer without the ARM64EC payload
            result = subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((check("x86_64"), check("arm64ec")), (0, 1))
            self.assertFalse((steam / "compatibilitytools.d" / VARIANTS["arm64ec"].directory).exists())
            make_fixture(steam, payload, VARIANTS["arm64ec"])
            result = subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((check("x86_64"), check("arm64ec")), (0, 0))
            self.assertNotEqual(subprocess.run([sys.executable, str(SCRIPT), "--check", "i386"], env=env,
                                               capture_output=True).returncode, 0)


if __name__ == "__main__":
    unittest.main()
