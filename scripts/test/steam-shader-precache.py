#!/usr/bin/env python3
"""Host-side checks of steam-shader-precache: what it replays, when it stops and what it remembers."""
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

# Loading the hook must not leave a __pycache__ in guest/layer (it would ship in the layer).
sys.dont_write_bytecode = True

path = Path(__file__).resolve().parents[2] / "guest/layer/usr/lib/steamac/steam-shader-precache"
loader = importlib.machinery.SourceFileLoader("steam_shader_precache", str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
precache = importlib.util.module_from_spec(spec)
loader.exec_module(precache)


class PrecacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.steam = root / "Steam"
        self.cgroup = root / "cgroup"
        self.apps = root / "cgroup/user.slice/user-1000.slice/user@1000.service/app.slice"
        self.apps.mkdir(parents=True)
        self.calls = root / "calls"
        self.runtime = root / "runtime"
        self.runtime.mkdir()
        self.pressure = self.runtime / "steamac-memory-pressure"
        self.replayer = root / "fossilize-replay"
        # A graceful stop may clear the condition before the caller reaps the child.
        self.replayer.write_text(
            '#!/bin/sh\ntrap \'if [ -n "$FAKE_TRIGGER" ]; then rm -f "$FAKE_TRIGGER"; fi; exit 0\' TERM\n'
            'echo "$@" >> "%s"\n'
            'if [ -n "$FAKE_TRIGGER" ]; then printf "%%s" "$FAKE_TRIGGER_VALUE" > "$FAKE_TRIGGER"; sleep 2; fi\n'
            'exit "$FAKE_EXIT"\n' % self.calls)
        self.replayer.chmod(0o755)
        self.env = patch.dict(os.environ, {
            "STEAMAC_STEAM_ROOT": str(self.steam), "STEAMAC_GFX_STATE": str(root / "state"),
            "STEAMAC_CGROUP_ROOT": str(self.cgroup), "STEAMAC_REPLAYER": str(self.replayer),
            "XDG_RUNTIME_DIR": str(self.runtime), "FAKE_TRIGGER": "", "FAKE_EXIT": "0"})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def foz(self, appid, rel, data=b"x"):
        p = self.steam / "steamapps/shadercache" / appid / "fozpipelinesv6" / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def scope(self, appid, procs="123\n"):
        d = self.apps / f"app-steam-app{appid}-4242.scope"
        d.mkdir(exist_ok=True)
        (d / "cgroup.procs").write_text(procs)
        return d

    def replayed(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_replays_swarm_bucket_and_local_archives_but_not_steam_bookkeeping(self):
        bucket = "steamapprun_pipeline_cache.eb3c3503f5dca012"
        keep = [self.foz("2005010", "steam_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steam_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapp_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapprun_pipeline_cache.db21f0fa1ed10133.1.foz")]
        self.foz("2005010", f"{bucket}/replay_cache.f7b3a89b2429379793aee7648453506a.foz")
        self.foz("2005010", f"{bucket}/steam_pipeline_cache_whitelist.foz")
        self.assertTrue(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        args = call.split()
        self.assertEqual(sorted(a for a in args if a.endswith(".foz")), sorted(map(str, keep)))

    def test_unchanged_archives_are_not_replayed_again_until_one_changes(self):
        p = self.foz("2005010", "steam_pipeline_cache.foz")
        self.foz("894020", "steam_pipeline_cache.foz")
        state = precache.load_state()
        precache.run_once(state)
        self.assertEqual(len(self.replayed()), 2)
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 2)
        p.write_bytes(b"grown by a download")
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 3)
        self.assertIn("2005010", self.replayed()[-1])

    def test_steam_scopes_are_not_games(self):
        self.scope(0)
        self.scope(769)
        self.scope(2005010, procs="")
        self.assertFalse(precache.game_running())
        self.scope(2005010)
        self.assertTrue(precache.game_running())

    def test_nothing_replays_while_a_game_runs(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.scope(1167630)
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])

    def interrupt_replay(self, trigger, value):
        self.foz("2005010", "steam_pipeline_cache.foz")
        with patch.dict(os.environ, FAKE_TRIGGER=str(trigger), FAKE_TRIGGER_VALUE=value), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(precache.load_state(), {})
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())
        self.assertEqual(len(self.replayed()), 2)

    def test_a_game_starting_stops_the_replay_even_if_the_game_exits_during_stop(self):
        self.interrupt_replay(self.scope(1167630, procs="") / "cgroup.procs", "123\n")

    def test_pressure_stops_the_replay_even_if_the_host_releases_it_during_stop(self):
        self.interrupt_replay(self.pressure, str(time.monotonic_ns() + 35_000_000_000))

    def test_active_pressure_blocks_replay_until_normal(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])
        self.assertEqual(precache.load_state(), {})
        self.pressure.unlink()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_expires_without_a_normal_message(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        deadline = time.monotonic_ns() + 35_000_000_000
        self.pressure.write_text(str(deadline))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline - 1):
            self.assertFalse(precache.run_once(precache.load_state()))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_does_not_carry_to_a_fresh_runtime_directory(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.runtime.rename(self.runtime.with_name("old-runtime"))
        self.runtime.mkdir()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_replay_failure_without_pressure_is_remembered(self):
        self.foz("2005010", "steam_pipeline_cache.foz")
        with patch.dict(os.environ, FAKE_EXIT="1"):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)


if __name__ == "__main__":
    unittest.main()
