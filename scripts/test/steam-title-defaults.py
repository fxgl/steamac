#!/usr/bin/env python3
"""Host-side ownership/device checks with real files and a stub Vulkan probe."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

path = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-title-defaults"
loader = importlib.machinery.SourceFileLoader("steam_title_defaults", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
titles = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
sys.path.insert(0, str(path.parent))
loader.exec_module(titles)
DRAGONS_DOGMA_2 = "2054970"
PRAGMATA = "3357650"
KEY = (*titles.VDF_PATH, DRAGONS_DOGMA_2, "LaunchOptions")
WORDS = " ".join(titles.TITLES[DRAGONS_DOGMA_2][0])


class TitleDefaultsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="steamac-title-test-")
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.config = self.home / ".local/share/Steam/userdata/123/config/localconfig.vdf"
        self.marker = self.home / ".config/steamac/title-defaults.json"
        self.bin = self.home / "bin"
        self.bin.mkdir()
        timeout = self.bin / "timeout"
        timeout.write_text('#!/bin/sh\nshift 3\nexec "$@"\n')
        timeout.chmod(0o755)
        probe = self.bin / "vulkaninfo"
        probe.write_text('#!' + sys.executable + '''
from pathlib import Path
import os, sys
home = Path(os.environ["HOME"])
with (home / "calls").open("a") as out:
    print("probe", file=out)
mode = (home / "mode").read_text()
if mode == "fail":
    sys.exit(1)
print("GPU0:")
print(" driverID = DRIVER_ID_MESA_LLVMPIPE")
print(" shaderBufferInt64Atomics = true")
print(" shaderImageInt64Atomics = true")
print(" sparseResidencyImage2D = true")
print("GPU1:")
print(" driverID = DRIVER_ID_MESA_VENUS")
print(" shaderBufferInt64Atomics =", mode)
print(" shaderImageInt64Atomics =", os.environ.get("TEST_IMAGE_ATOMICS", mode))
print(" sparseResidencyImage2D =", os.environ.get("TEST_SPARSE_IMAGE_RESIDENCY", "false"))
''')
        probe.chmod(0o755)
        (self.home / "mode").write_text("true")
        self.env = dict(os.environ, HOME=str(self.home), XDG_RUNTIME_DIR=str(self.home / "runtime"),
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.set_options(None)

    def set_options(self, value):
        self.config.parent.mkdir(parents=True, exist_ok=True)
        text = '"UserLocalConfigStore" { "Unrelated" "keep" } // retained\n'
        if value is not None:
            text = titles.vdf_set(text, KEY, value)
        self.config.write_text(text)

    def options(self):
        values, _, _ = titles.vdf_entries(self.config.read_text())
        stored = values.get(tuple(part.lower() for part in KEY))
        return stored[0] if stored else None

    def state(self, appid=DRAGONS_DOGMA_2):
        return json.loads(self.marker.read_text())["accounts"]["123"][appid]

    def run_script(self):
        result = subprocess.run([sys.executable, "-B", str(path)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('"Unrelated" "keep"', self.config.read_text())
        self.assertTrue(self.config.read_text().endswith('// retained\n'))
        return result.stderr

    def test_unterminated_quote_leaves_config_untouched(self):
        bad = self.config.read_bytes().replace(b" // retained\n", b' " // retained\n')
        self.config.write_bytes(bad)
        self.assertIn("invalid VDF token", self.run_script())
        self.assertEqual(self.config.read_bytes(), bad)
        self.assertFalse((self.home / "calls").exists())
        self.assertNotIn("123", json.loads(self.marker.read_text()).get("accounts", {}))

    def test_apply_idempotence_and_revert(self):
        for previous in (None, "", "FOO=bar %command% --custom"):
            with self.subTest(previous=previous):
                self.marker.unlink(missing_ok=True)
                self.set_options(previous)
                (self.home / "mode").write_text("true")
                self.run_script()
                expected = WORDS + " " + (previous or "%command%")
                self.assertEqual(self.options(), expected)
                self.assertEqual(self.state()["previous"], previous)
                config, marker = self.config.read_bytes(), self.marker.read_bytes()
                self.run_script()
                self.assertEqual(self.config.read_bytes(), config)
                self.assertEqual(self.marker.read_bytes(), marker)
                (self.home / "mode").write_text("false")
                self.run_script()
                self.assertEqual(self.options(), previous)
                self.assertEqual(self.state()["last"], previous)
                self.assertFalse(self.state()["active"])
                self.run_script()
                self.assertEqual(self.options(), previous)
                (self.home / "mode").write_text("true")
                self.run_script()
                self.assertEqual(self.options(), expected)

    def test_user_edit_wins_without_probe(self):
        self.env["TEST_SPARSE_IMAGE_RESIDENCY"] = "true"
        self.run_script()
        original = {}
        user_options = "USER=1 %command%"
        for appid in (DRAGONS_DOGMA_2, PRAGMATA):
            self.assertTrue(self.state(appid)["active"])
            original[appid] = self.app_options(appid)
            self.set_app_options(appid, user_options)
        calls = (self.home / "calls").read_bytes()
        self.run_script()
        self.assertEqual((self.home / "calls").read_bytes(), calls)
        for appid, options in original.items():
            self.assertEqual(self.app_options(appid), user_options)
            self.assertTrue(self.state(appid)["user"])
            self.set_app_options(appid, options)
        self.run_script()
        self.assertEqual((self.home / "calls").read_bytes(), calls)

    def test_hand_added_words_become_owned(self):
        self.set_options(WORDS + " %command% --hand")
        self.run_script()
        self.assertEqual(self.state()["last"], self.options())
        (self.home / "mode").write_text("false")
        self.run_script()
        self.assertEqual(self.options(), "%command% --hand")
        (self.home / "mode").write_text("true")
        self.run_script()
        self.set_options("%command% --hand")
        self.run_script()
        self.assertTrue(self.state()["user"])

    def test_corrupt_markers_recover(self):
        for broken in ("{", "[]", '{"accounts": []}', '{"accounts":{"123":{"2054970":false}}}'):
            with self.subTest(marker=broken):
                self.set_options(None)
                self.marker.parent.mkdir(parents=True, exist_ok=True)
                self.marker.write_text(broken)
                self.assertIn("ignoring corrupt marker", self.run_script())
                self.assertEqual(self.options(), WORDS + " %command%")
                self.assertTrue(self.state()["active"])

    def test_false_venus_is_not_cpu_features(self):
        (self.home / "mode").write_text("false")
        self.run_script()
        self.assertIsNone(self.options())
        self.assertNotIn("last", self.state())

    def test_raw_arguments_do_not_probe(self):
        raw_options = {DRAGONS_DOGMA_2: "--raw-dd2", PRAGMATA: "--raw-pragmata"}
        for appid, options in raw_options.items():
            self.set_app_options(appid, options)
        self.run_script()
        for appid, options in raw_options.items():
            self.assertEqual(self.app_options(appid), options)
        self.assertFalse((self.home / "calls").exists())

    def test_failed_probe_does_not_apply_or_revert(self):
        (self.home / "mode").write_text("fail")
        self.run_script()
        self.assertIsNone(self.options())
        (self.home / "mode").write_text("true")
        self.run_script()
        ours = self.options()
        (self.home / "mode").write_text("fail")
        self.run_script()
        self.assertEqual(self.options(), ours)
        (self.bin / "vulkaninfo").unlink()
        self.run_script()
        self.assertEqual(self.options(), ours)

    def test_failed_config_write_does_not_claim_ownership(self):
        # Exercise main in-process only for the write failure; the probe/file scenarios
        # above run the actual script with an isolated HOME and PATH.
        from unittest.mock import patch
        real_write = titles.atomic_write

        def fail_config(config, text):
            if config == self.config:
                raise OSError("stub config write failure")
            return real_write(config, text)

        with patch.dict(os.environ, self.env), patch.object(titles, "_features", None), patch.object(titles, "atomic_write", fail_config):
            titles.main()
        self.assertIsNone(self.options())
        self.assertNotIn("last", self.state())

    def profiles(self, games):
        path = self.home / ".config/steamac/game-profiles.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"v": 1, "games": games}))

    def app_options(self, appid):
        values, _, _ = titles.vdf_entries(self.config.read_text())
        stored = values.get(tuple(part.lower() for part in (*titles.VDF_PATH, appid, "LaunchOptions")))
        return stored[0] if stored else None

    def set_app_options(self, appid, value):
        key = (*titles.VDF_PATH, appid, "LaunchOptions")
        self.config.write_text(titles.vdf_set(self.config.read_text(), key, value))

    def test_pragmata_default_follows_venus_capabilities(self):
        baseline = "USER=1 %command% --custom"
        self.set_app_options(PRAGMATA, baseline)
        self.run_script()
        self.assertEqual(self.app_options(PRAGMATA), baseline)

        self.env["TEST_SPARSE_IMAGE_RESIDENCY"] = "true"
        self.env["TEST_IMAGE_ATOMICS"] = "false"
        self.run_script()
        self.assertEqual(self.app_options(PRAGMATA), baseline)

        self.env["TEST_IMAGE_ATOMICS"] = "true"
        self.run_script()
        self.assertEqual(self.app_options(PRAGMATA),
                         "VKD3D_DISABLE_EXTENSIONS= VKD3D_SHADER_MODEL=6_6 " + baseline)

        (self.home / "mode").write_text("false")
        self.run_script()
        self.assertEqual(self.app_options(PRAGMATA), baseline)

    def test_profile_apply_change_remove_restores_baseline(self):
        key = (*titles.VDF_PATH, "570", "LaunchOptions")
        baseline = "USER=1 %command% --custom"
        self.config.write_text(titles.vdf_set(self.config.read_text(), key, baseline))
        self.profiles({"570": {"env": "PROTON_LOG=1 DXVK_HUD=fps"}})
        self.run_script()
        self.assertEqual(self.app_options("570"), "PROTON_LOG=1 DXVK_HUD=fps " + baseline)
        self.profiles({"570": {"env": "PROTON_LOG=0"}})
        self.run_script()
        self.assertEqual(self.app_options("570"), "PROTON_LOG=0 " + baseline)
        self.profiles({})
        self.run_script()
        self.assertEqual(self.app_options("570"), baseline)
        self.run_script()
        self.assertEqual(self.app_options("570"), baseline)

    def test_profile_removal_restores_absent_value(self):
        self.profiles({"570": {"env": "PROTON_LOG=1"}})
        self.run_script()
        self.assertEqual(self.app_options("570"), "PROTON_LOG=1 %command%")
        self.profiles({})
        self.run_script()
        self.assertIsNone(self.app_options("570"))

    def test_profile_user_edit_wins_after_change_and_removal(self):
        self.profiles({"570": {"env": "PROTON_LOG=1"}})
        self.run_script()
        key = (*titles.VDF_PATH, "570", "LaunchOptions")
        self.config.write_text(titles.vdf_set(self.config.read_text(), key, "USER=1 %command%"))
        self.profiles({"570": {"env": "PROTON_LOG=0"}})
        self.run_script()
        self.assertEqual(self.app_options("570"), "USER=1 %command%")
        self.profiles({})
        self.run_script()
        self.assertEqual(self.app_options("570"), "USER=1 %command%")

    def test_profile_overrides_builtin_without_feature_gate(self):
        (self.home / "mode").write_text("false")
        profiles = {DRAGONS_DOGMA_2: {"env": "PROTON_LOG=1"}, PRAGMATA: {"env": "PROTON_LOG=0"}}
        self.profiles(profiles)
        self.run_script()
        for appid, profile in profiles.items():
            self.assertEqual(self.app_options(appid), profile["env"] + " %command%")
        self.assertFalse((self.home / "calls").exists())
        self.profiles({})
        self.run_script()
        for appid in profiles:
            self.assertIsNone(self.app_options(appid))
        (self.home / "mode").write_text("true")
        self.env["TEST_SPARSE_IMAGE_RESIDENCY"] = "true"
        self.run_script()
        for appid in profiles:
            self.assertEqual(self.app_options(appid), " ".join(titles.TITLES[appid][0]) + " %command%")

    def test_forza_has_no_forced_launch_options(self):
        self.assertNotIn("1293830", titles.TITLES)
        self.run_script()
        self.assertIsNone(self.app_options("1293830"))
        self.profiles({"1293830": {"env": "VKD3D_CONFIG=dxr"}})
        self.run_script()
        self.assertEqual(self.app_options("1293830"), "VKD3D_CONFIG=dxr %command%")
        self.profiles({})
        self.run_script()
        self.assertIsNone(self.app_options("1293830"))
        key = (*titles.VDF_PATH, "1293830", "LaunchOptions")
        self.config.write_text(titles.vdf_set(self.config.read_text(), key, "USER=1 %command%"))
        self.run_script()
        self.assertEqual(self.app_options("1293830"), "USER=1 %command%")

    def test_profile_values_are_shell_data(self):
        self.profiles({"570": {"env": "VKD3D_CONFIG=foo;bar PROTON_LOG="}})
        self.run_script()
        self.assertEqual(self.app_options("570"), "VKD3D_CONFIG='foo;bar' PROTON_LOG= %command%")

    def test_steam_start_snapshot_wins_over_new_host_edit(self):
        self.profiles({"570": {"env": "PROTON_LOG=0"}})
        snapshot = self.home / "runtime/steamac/game-profiles.json"
        snapshot.parent.mkdir(parents=True)
        snapshot.write_text(json.dumps({"v": 1, "games": {"570": {"env": "PROTON_LOG=1"}}}))
        self.run_script()
        self.assertEqual(self.app_options("570"), "PROTON_LOG=1 %command%")


if __name__ == "__main__":
    unittest.main()
