#!/usr/bin/env python3
"""Host-side ownership checks with real files."""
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
GAME = "570"
KEY = (*titles.VDF_PATH, GAME, "LaunchOptions")
WORDS = "PROTON_LOG=1 DXVK_HUD=fps"
SHIPPED = path.with_name("launch-options.json")
DEFAULT = {"env": "VN_PERF=a,b DXVK_HUD=0", "command": "bash -c 'exec \"${@/a\\/b.exe/c.exe}\"' -- %command%"}
DEFAULT_OPTIONS = DEFAULT["env"] + " " + DEFAULT["command"]


class TitleDefaultsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="steamac-title-test-")
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.config = self.home / ".local/share/Steam/userdata/123/config/localconfig.vdf"
        self.marker = self.home / ".config/steamac/title-defaults.json"
        self.env = dict(os.environ, HOME=str(self.home), XDG_RUNTIME_DIR=str(self.home / "runtime"),
                        STEAMAC_LAUNCH_OPTIONS=str(self.home / "launch-options.json"))
        self.defaults({})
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

    def state(self, appid=GAME):
        return json.loads(self.marker.read_text())["accounts"]["123"][appid]

    def run_script(self):
        result = subprocess.run([sys.executable, "-B", str(path)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('"Unrelated" "keep"', self.config.read_text())
        self.assertTrue(self.config.read_text().endswith('// retained\n'))
        return result.stderr

    def test_unterminated_quote_leaves_config_untouched(self):
        self.profiles({GAME: {"env": WORDS}})
        bad = self.config.read_bytes().replace(b" // retained\n", b' " // retained\n')
        self.config.write_bytes(bad)
        self.assertIn("invalid VDF token", self.run_script())
        self.assertEqual(self.config.read_bytes(), bad)
        self.assertNotIn("123", json.loads(self.marker.read_text()).get("accounts", {}))

    def test_apply_idempotence_and_revert(self):
        for previous in (None, "", "FOO=bar %command% --custom"):
            with self.subTest(previous=previous):
                self.marker.unlink(missing_ok=True)
                self.set_options(previous)
                self.profiles({GAME: {"env": WORDS}})
                self.run_script()
                expected = WORDS + " " + (previous or "%command%")
                self.assertEqual(self.options(), expected)
                self.assertEqual(self.state()["previous"], previous)
                config, marker = self.config.read_bytes(), self.marker.read_bytes()
                self.run_script()
                self.assertEqual(self.config.read_bytes(), config)
                self.assertEqual(self.marker.read_bytes(), marker)
                self.profiles({})
                self.run_script()
                self.assertEqual(self.options(), previous)
                self.assertFalse(self.state()["active"])
                self.profiles({GAME: {"env": WORDS}})
                self.run_script()
                self.assertEqual(self.options(), expected)

    def defaults(self, games):
        (self.home / "launch-options.json").write_text(json.dumps(games))

    def test_shipped_defaults_are_valid(self):
        shipped = json.loads(SHIPPED.read_text())
        self.assertEqual(list(shipped), sorted(shipped, key=int))
        for appid, entry in shipped.items():
            with self.subTest(appid=appid):
                self.assertLessEqual(set(entry), {"game", "env", "command", "reason", "tested"})
                self.assertTrue(entry["game"] and entry["reason"] and entry["tested"])
                self.assertTrue(entry.get("env") or entry.get("command"))
                titles.env_words(entry.get("env", ""))
                command = entry.get("command", "%command%")
                self.assertEqual(command.count("%command%"), 1)
                subprocess.run(["bash", "-n", "-c", command.replace("%command%", "'a b' c")], check=True)

    def test_default_applies_only_without_own_options(self):
        self.defaults({GAME: DEFAULT})
        for own in ("FOO=1 %command%", "--raw"):
            self.set_options(own)
            self.run_script()
            self.assertEqual(self.options(), own)
        for own in (None, ""):
            with self.subTest(own=own):
                self.marker.unlink(missing_ok=True)
                self.set_options(own)
                self.defaults({GAME: DEFAULT})
                self.run_script()
                self.assertEqual(self.options(), DEFAULT_OPTIONS)
                config, marker = self.config.read_bytes(), self.marker.read_bytes()
                self.run_script()
                self.assertEqual((self.config.read_bytes(), self.marker.read_bytes()), (config, marker))
                # Dropped from a later version
                self.defaults({})
                self.run_script()
                self.assertEqual(self.options(), own)

    def test_clearing_a_default_in_steam_wins(self):
        self.defaults({GAME: DEFAULT})
        self.run_script()
        self.set_options("")
        self.run_script()
        self.run_script()
        self.assertEqual(self.options(), "")

    def test_hand_pasted_default_becomes_owned(self):
        self.defaults({GAME: DEFAULT})
        self.set_options(DEFAULT_OPTIONS)
        self.run_script()
        self.defaults({})
        self.run_script()
        self.assertIsNone(self.options())

    def test_profile_words_win_over_the_default(self):
        self.defaults({GAME: DEFAULT})
        self.run_script()
        self.profiles({GAME: {"env": "DXVK_HUD=fps"}})
        self.run_script()
        self.assertEqual(self.options(), "VN_PERF=a,b DXVK_HUD=fps " + DEFAULT["command"])
        self.profiles({})
        self.run_script()
        self.assertEqual(self.options(), DEFAULT_OPTIONS)
        # With options of the user's own the profile still applies, the default does not.
        self.marker.unlink()
        self.set_options("USER=1 %command%")
        self.profiles({GAME: {"env": "DXVK_HUD=fps"}})
        self.run_script()
        self.assertEqual(self.options(), "DXVK_HUD=fps USER=1 %command%")

    def test_builtin_entries_of_older_versions_go(self):
        words = list(titles.LEGACY_WORDS)
        ours = " ".join(words) + " USER=1 %command%"
        for marker in ({"last": ours}, {"last": ours, "previous": "USER=1 %command%", "active": True, "words": words}):
            with self.subTest(marker=marker):
                self.set_app_options("2054970", ours)
                self.marker.parent.mkdir(parents=True, exist_ok=True)
                self.marker.write_text(json.dumps({"accounts": {"123": {"2054970": marker}}}))
                self.run_script()
                self.assertEqual(self.app_options("2054970"), "USER=1 %command%")
                self.assertFalse(self.state("2054970")["active"])
                self.run_script()
                self.assertEqual(self.app_options("2054970"), "USER=1 %command%")
        # Edited since: the user's
        self.marker.write_text(json.dumps({"accounts": {"123": {"2054970": {"last": ours, "words": words}}}}))
        self.set_app_options("2054970", ours + " --mine")
        self.run_script()
        self.assertEqual(self.app_options("2054970"), ours + " --mine")

    def test_hand_added_words_become_owned(self):
        self.profiles({GAME: {"env": WORDS}})
        self.set_options(WORDS + " %command% --hand")
        self.run_script()
        self.assertEqual(self.state()["last"], self.options())
        self.profiles({})
        self.run_script()
        self.assertEqual(self.options(), "%command% --hand")

    def test_corrupt_markers_recover(self):
        self.profiles({GAME: {"env": WORDS}})
        for broken in ("{", "[]", '{"accounts": []}', '{"accounts":{"123":{"570":false}}}'):
            with self.subTest(marker=broken):
                self.set_options(None)
                self.marker.write_text(broken)
                self.assertIn("ignoring corrupt marker", self.run_script())
                self.assertEqual(self.options(), WORDS + " %command%")
                self.assertTrue(self.state()["active"])

    def test_raw_arguments_stay(self):
        self.profiles({GAME: {"env": WORDS}})
        self.set_options("--raw")
        self.run_script()
        self.assertEqual(self.options(), "--raw")

    def test_failed_config_write_does_not_claim_ownership(self):
        # Exercise main in-process only for the write failure; the other scenarios
        # above run the actual script with an isolated HOME and PATH.
        from unittest.mock import patch
        real_write = titles.atomic_write

        def fail_config(config, text):
            if config == self.config:
                raise OSError("stub config write failure")
            return real_write(config, text)

        self.profiles({GAME: {"env": WORDS}})
        with patch.dict(os.environ, self.env), patch.object(titles, "atomic_write", fail_config):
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
