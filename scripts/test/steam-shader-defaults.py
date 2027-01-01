#!/usr/bin/env python3
"""guest/layer/usr/lib/steamac/steam-shader-defaults against config.vdf files of earlier launchers."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-shader-defaults"
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPT.parent))
from steam_vdf import vdf_entries, vdf_set

BLOCK = ("InstallConfigStore", "Software", "Valve", "Steam", "ShaderCacheManager")
OFF, BACKGROUND = "DisableShaderCache", "EnableShaderBackgroundProcessing"


class ShaderDefaultsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.config = Path(self.tmp.name) / ".local/share/Steam/config/config.vdf"
        self.config.parent.mkdir(parents=True)
        self.marker = self.config.with_name("steamac-shader-defaults")

    def write(self, marker, **values):
        text = '"InstallConfigStore"\n{\n\t"Software"\n\t{\n\t\t"Valve"\n\t\t{\n\t\t\t"Steam"\n\t\t\t{\n' \
               '\t\t\t\t"Other"\t\t"keep"\n\t\t\t}\n\t\t}\n\t}\n}\n'
        for name, value in values.items():
            text = vdf_set(text, (*BLOCK, name), value)
        self.config.write_text(text)
        self.marker.unlink(missing_ok=True)
        if marker is not None:
            self.marker.write_text(marker)

    def values(self):
        result = subprocess.run([sys.executable, "-B", str(SCRIPT)], env=dict(os.environ, HOME=self.tmp.name),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        entries, _, _ = vdf_entries(self.config.read_text())
        self.assertEqual(entries[("installconfigstore", "software", "valve", "steam", "other")][0], "keep")
        return {path[-1]: value[0] for path, value in entries.items() if "shadercachemanager" in path}

    def test_what_we_wrote_is_taken_back(self):
        self.write("2\n", **{BACKGROUND: "1", "HasCurrentBucket": "1"})
        self.assertEqual(self.values(), {"hascurrentbucket": "1"})
        self.write("", **{OFF: "1", BACKGROUND: "0"})
        self.assertEqual(self.values(), {})

    def test_what_was_chosen_in_steam_stays(self):
        for marker, chosen in (("2\n", {OFF: "1", BACKGROUND: "0"}), ("", {OFF: "1", BACKGROUND: "1"}),
                               ("", {OFF: "0", BACKGROUND: "0"}), (None, {BACKGROUND: "1"})):
            with self.subTest(marker=marker, chosen=chosen):
                self.write(marker, **chosen)
                self.assertEqual(self.values(), {name.lower(): value for name, value in chosen.items()})

    def test_turned_on_again_later_stays(self):
        self.write("2\n", **{BACKGROUND: "1"})
        self.values()
        self.config.write_text(vdf_set(self.config.read_text(), (*BLOCK, BACKGROUND), "1"))
        self.assertEqual(self.values(), {BACKGROUND.lower(): "1"})


if __name__ == "__main__":
    unittest.main()
