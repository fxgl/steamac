#!/usr/bin/env python3
"""Exercise the guest session's Gamescope arguments and native cursor PNGs."""

from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib


SESSION = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamos/gamescope-session"
KEY = "steamac.cursor_scale_height="
FFMPEG = shutil.which("ffmpeg")
PNG_HEADER = b"\x89PNG\r\n\x1a\n"


def stock_png():
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    return (PNG_HEADER + chunk(b"IHDR", struct.pack(">IIBBBBB", 32, 32, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress((b"\0" + b"\xff\0\xff\xff" * 32) * 32))
            + chunk(b"IEND", b""))


class CursorSizeTests(unittest.TestCase):
    def run_session(self, cmdline, *, ffmpeg=None, inherited=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (root / "run").mkdir()
            (root / "cmdline").write_text(cmdline + "\n")
            (root / "cleanup").touch()
            (root / "stock-cursor.png").write_bytes(stock_png())

            def command(name, body):
                path = bin_dir / name
                path.write_text("#!/bin/bash\n" + body + "\n")
                path.chmod(0o755)

            for name in ("ln", "mkfifo", "rm"):
                (bin_dir / name).symlink_to(shutil.which(name))
            # Keep the fixture portable and PATH isolated (there may be no flock on the host).
            command("mktemp", "printf 'run\\n'")
            command("flock", ":")
            command("gamescope", "printf '%s\\n' \"${XCURSOR_SIZE-<unset>}\" \"$@\"")
            if ffmpeg == "fail":
                command("ffmpeg", 'printf partial > "${@: -1}"; exit 1')
            elif ffmpeg is not None:
                (bin_dir / "ffmpeg").symlink_to(ffmpeg)

            # Redirect the absolute guest paths, leaving the session logic intact.
            script = (SESSION.read_text().replace("/proc/cmdline", "cmdline")
                      .replace("/usr/lib/steamos/gamescope-cleanup", "./cleanup")
                      .replace("/usr/share/steamos/steamos-cursor.png", "stock-cursor.png"))
            env = {"PATH": str(bin_dir), "XDG_RUNTIME_DIR": str(root)}
            if inherited is not None:
                env["XCURSOR_SIZE"] = inherited
            run = subprocess.run(["/bin/bash", "-c", script], cwd=root, env=env,
                                 check=True, text=True, capture_output=True, timeout=5)
            xcursor, *args = run.stdout.splitlines()

            def arg(flag):
                return args[args.index(flag) + 1]

            cursor = arg("--cursor")
            png = (root / cursor).read_bytes()
            self.assertEqual(png[:8], PNG_HEADER)
            dimensions = struct.unpack_from(">II", png, 16)
            return (arg("--cursor-scale-height"), arg("--cursor-hotspot"), cursor, dimensions, xcursor), run.stderr

    @unittest.skipUnless(FFMPEG, "ffmpeg is required to exercise successful image resizing")
    def test_native_presets(self):
        for preset, pixels, hotspot in (("0", 24, "4,2"), ("30", 48, "8,5")):
            with self.subTest(preset=preset):
                result, _ = self.run_session(KEY + preset, ffmpeg=FFMPEG, inherited="64")
                self.assertEqual(result, ("0", hotspot, "run/cursor.png", (pixels, pixels), str(pixels)))

    def test_scaled_presets_and_invalid_override(self):
        cases = [("rootwait", "720"), (KEY + "720", "720"),
                 (KEY + "360", "360"), (KEY + "240", "240"),
                 (f"{KEY}360\trootwait\n{KEY}240", "240")]
        cases.extend((f"{KEY}360 {KEY}{bad}", "720") for bad in ("", "030", "+30", "-0", "720px", "48"))
        for cmdline, scale in cases:
            with self.subTest(cmdline=cmdline):
                result, log = self.run_session(cmdline)
                self.assertEqual(result, (scale, "5,3", "stock-cursor.png", (32, 32), "<unset>"))
                self.assertNotIn("Failed to resize", log)

    def test_resize_failure_uses_entire_default_configuration(self):
        for preset in ("0", "30"):
            for ffmpeg, inherited in ((None, None), ("fail", "64")):
                with self.subTest(preset=preset, ffmpeg=ffmpeg):
                    result, log = self.run_session(KEY + preset, ffmpeg=ffmpeg, inherited=inherited)
                    self.assertEqual(result, ("720", "5,3", "stock-cursor.png", (32, 32), inherited or "<unset>"))
                    self.assertIn("using the default cursor size", log)


if __name__ == "__main__":
    unittest.main()
