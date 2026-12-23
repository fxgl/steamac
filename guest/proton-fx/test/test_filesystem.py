"""Run on Linux: python3 -B -m unittest discover -s guest/proton-fx/test -v."""
from contextlib import redirect_stderr, redirect_stdout
import errno
import fcntl
from io import StringIO
import json
import os
from pathlib import Path
import runpy
import select
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "proton-fx"
DLL_DIR = "files/lib/wine/aarch64-windows"


def pe_stub(body):
    """Small ARM64X signature fixture: one x64 stub with room for a thunk after it."""
    image = bytearray(b"\xcc" * 0x1000)
    image[:2] = b"MZ"
    struct.pack_into("<I", image, 0x3C, 0x40)
    image[0x40:0x44] = b"PE\0\0"
    struct.pack_into("<HH", image, 0x44, 0xA64E, 1)
    struct.pack_into("<H", image, 0x54, 0)
    image[0x58:0x60] = b".hexpthk"
    struct.pack_into("<IIII", image, 0x60, 16, 0x400, 0xC00, 0x400)
    image[0x300:0x300 + len(body)] = body
    image[0x400:0x40A] = bytes.fromhex("488bc448895820555de9")
    struct.pack_into("<i", image, 0x40A, 0x300 - 0x40E)
    return image


@unittest.skipUnless(sys.platform == "linux", "Proton FX uses Linux procfs and renameat2")
class FilesystemTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.stock = self.root / "stock"
        self.tool = self.root / "compatibilitytools.d/fx"
        dlls = self.stock / DLL_DIR
        dlls.mkdir(parents=True)
        (self.stock / "version").write_text("test v1\n")
        (dlls / "kernel32.dll").write_bytes(pe_stub(bytes.fromhex("404a40b9c0035fd6")))
        (dlls / "kernelbase.dll").write_bytes(pe_stub(bytes.fromhex("1ffc00715f6a00b988000054484e208b")))
        self.env = dict(os.environ, HOME=str(self.root), PROTON_FX_STOCK=str(self.stock), PROTON_FX_TOOL=str(self.tool))
        with patch.dict(os.environ, self.env):
            self.main = runpy.run_path(str(SCRIPT))["main"]

    def cli(self, command, *, code=0, stock=None, tool=None, hook=None):
        output = StringIO()
        state = self.main.__globals__
        settings = {"STOCK": stock or self.stock, "TOOL": tool or self.tool}
        if hook is not None:
            settings.update(hook(state))
        with patch.dict(state, settings), redirect_stderr(output), redirect_stdout(output):
            result = self.main([str(SCRIPT), command])
        self.assertEqual(result, code, output.getvalue())
        return output.getvalue()

    def test_build_update_remove_leave_stock_and_legacy_slots_alone(self):
        self.tool.parent.mkdir()
        old = self.tool.with_suffix(".old")
        old.mkdir()
        (old / "keep").write_bytes(b"old folder is not ours")
        new = self.tool.with_suffix(".new")
        new.symlink_to(self.stock)
        (self.stock / "keep").write_bytes(b"stock data")
        (self.stock / "compatibilitytool.vdf").symlink_to("keep")
        (self.stock / DLL_DIR / "kernel32.dll.fx-new").symlink_to("../../../../keep")
        stock_dlls = {p.name: p.read_bytes() for p in (self.stock / DLL_DIR).glob("*.dll")}

        self.cli("build")
        self.assertIn("[current]", self.cli("status"))
        for name, original in stock_dlls.items():
            self.assertNotEqual((self.tool / DLL_DIR / name).read_bytes(), original)
        self.assertEqual((self.tool / "keep").read_bytes(), b"stock data")
        (self.stock / "version").write_text("test v2\n")
        self.assertIn("STOCK HAS CHANGED", self.cli("status"))
        (self.tool / DLL_DIR / "kernel32.dll").unlink()
        self.assertIn("FILE CHANGED", self.cli("status"))
        alias = self.root / "aliases"
        alias.symlink_to(self.tool.parent)
        self.cli("build", tool=alias / self.tool.name)
        self.assertIn("test v2  [current]", self.cli("status"))
        self.cli("remove", tool=alias / self.tool.name)
        self.assertIn("not built", self.cli("status"))
        self.assertEqual(set(self.tool.parent.iterdir()), {new, old})
        self.assertEqual((old / "keep").read_bytes(), b"old folder is not ours")
        self.assertEqual(new.readlink(), self.stock)
        self.assertEqual((self.stock / "keep").read_bytes(), b"stock data")
        self.assertEqual((self.stock / "compatibilitytool.vdf").readlink(), Path("keep"))
        for name, original in stock_dlls.items():
            self.assertEqual((self.stock / DLL_DIR / name).read_bytes(), original)

    def test_unmanaged_tool_and_receipts_are_rejected(self):
        self.cli("build")
        receipt = self.tool / "proton-fx.json"
        for kind in ("file", "directory", "symlink", "dangling", "copied", "linked", "malformed", "fifo"):
            with self.subTest(kind=kind):
                target = self.tool.with_name(kind)
                if kind == "file":
                    target.write_bytes(b"not Proton")
                elif kind in ("symlink", "dangling"):
                    target.symlink_to(self.tool if kind == "symlink" else self.root / "missing")
                else:
                    target.mkdir()
                    marker = target / receipt.name
                    if kind == "copied":
                        shutil.copyfile(receipt, marker)
                    elif kind == "linked":
                        marker.symlink_to(receipt)
                    elif kind == "malformed":
                        record = json.loads(receipt.read_text())
                        record["inode"] = target.stat().st_ino
                        record["applied"][0]["file"] = "../fx/" + DLL_DIR + "/kernel32.dll"
                        marker.write_text(json.dumps(record))
                    elif kind == "fifo":
                        os.mkfifo(marker)
                before = target.lstat()
                for command in ("build", "remove"):
                    result = self.cli(command, code=1, tool=target)
                    self.assertIn("unmanaged", result)
                    self.assertEqual(target.lstat().st_ino, before.st_ino)
                self.assertIn("[current]", self.cli("status"))

    def test_stock_path_overlaps_are_rejected_even_through_aliases(self):
        alias = self.root / "alias"
        alias.symlink_to(self.root)
        for target in (self.stock, self.root, self.stock / "never-created/fx", alias / self.stock.name,
                       alias / self.stock.name / "never-created/fx"):
            with self.subTest(target=target):
                for command in ("build", "remove"):
                    self.assertIn("must not overlap", self.cli(command, code=1, tool=target))
        self.cli("build")
        # Even a genuinely managed tree must not be changed if given as the stock source.
        via_link = self.root / "pretend-stock"
        via_link.symlink_to(self.tool)
        for command in ("build", "remove"):
            self.assertIn("must not overlap", self.cli(command, code=1, stock=via_link))
        self.assertEqual((self.stock / "version").read_text(), "test v1\n")
        self.assertFalse((self.stock / "never-created").exists())
        self.assertIn("[current]", self.cli("status"))

    def test_staging_or_exchange_failure_keeps_previous_install(self):
        self.cli("build")
        previous = self.tool.stat().st_ino
        receipt = (self.tool / "proton-fx.json").read_bytes()
        (self.stock / "version").write_text("test v2\n")
        outside = self.root / "outside"
        outside.write_bytes(b"outside")
        link = self.stock / "outside-link"
        link.symlink_to(outside)
        self.assertIn("links outside", self.cli("build", code=1))
        link.unlink()

        def fail_rename(source, destination, flags):
            raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))

        self.cli("build", code=1, hook=lambda _: {"rename": fail_rename})
        self.assertEqual(self.tool.stat().st_ino, previous)
        self.assertEqual((self.tool / "proton-fx.json").read_bytes(), receipt)
        self.assertEqual(outside.read_bytes(), b"outside")
        self.assertEqual(list(self.tool.parent.iterdir()), [self.tool])
        self.assertIn("test v1  [STOCK HAS CHANGED", self.cli("status"))

    def test_new_arrival_is_not_clobbered_at_publication(self):
        for update in (False, True):
            with self.subTest(update=update):
                prior = self.root / "prior-fx"
                if update:
                    self.cli("build")
                newcomer = None

                def late_arrival(globals_):
                    rename = globals_["rename"]

                    def install(source, destination, flags):
                        nonlocal newcomer
                        if newcomer is None:
                            if update:
                                destination.rename(prior)
                            destination.mkdir()
                            newcomer = destination.stat().st_ino
                        rename(source, destination, flags)

                    return {"rename": install}

                self.cli("build", code=1, hook=late_arrival)
                self.assertEqual(self.tool.stat().st_ino, newcomer)
                self.assertEqual(list(self.tool.iterdir()), [])
                self.assertEqual(list(self.tool.parent.iterdir()), [self.tool])
                if update:
                    self.assertTrue((prior / "proton-fx.json").is_file())
                self.tool.rmdir()

    def test_lock_covers_private_staging_and_serializes_removal(self):
        self.cli("build")
        hold_build = """
import runpy, sys
script = sys.argv[1]
main = runpy.run_path(script)['main']
real_stage = main.__globals__['stage_patched_copy']
def hold(*args):
    applied = real_stage(*args)
    print(args[0], flush=True)
    sys.stdin.readline()
    return applied
main.__globals__['stage_patched_copy'] = hold
sys.exit(main([script, 'build']))
"""
        with subprocess.Popen([sys.executable, "-B", "-c", hold_build, str(SCRIPT)], env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as build:
            try:
                self.assertTrue(select.select([build.stdout], [], [], 5)[0], "build did not reach staging")
                staging = Path(build.stdout.readline().strip())
                self.assertTrue((staging / "proton-fx.json").is_file())
                self.assertEqual(stat.S_IMODE(staging.parent.stat().st_mode), 0o700)
                fd = os.open(self.tool.parent, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    os.close(fd)
                with subprocess.Popen([sys.executable, "-B", str(SCRIPT), "remove"], env=self.env) as remove:
                    build.stdin.close()
                    self.assertEqual(build.wait(timeout=5), 0)
                    self.assertEqual(remove.wait(timeout=5), 0)
            finally:
                if build.poll() is None:
                    build.kill()
        self.assertFalse(self.tool.exists())
        self.assertEqual(list(self.tool.parent.iterdir()), [])

    def test_in_use_tool_stays_installed(self):
        shutil.copy2(shutil.which("sleep"), self.stock / "sleep")
        self.cli("build")
        with subprocess.Popen([str(self.tool / "sleep"), "20"]) as running:
            try:
                self.assertIn("in use:  yes", self.cli("status"))
                for command in ("build", "remove"):
                    self.assertIn("a game is running", self.cli(command, code=1))
            finally:
                running.terminate()
        shutil.rmtree(self.stock)
        self.cli("remove")
        self.assertFalse(self.tool.exists())


if __name__ == "__main__":
    unittest.main()
