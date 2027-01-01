#!/usr/bin/env python3
"""Host-side checks of steam-shader-precache: what it replays, when it stops and what it remembers."""
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import struct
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
with patch.object(sys, "path", [str(path.parent), *sys.path]):
    loader.exec_module(precache)

# Steam's archive of the pipelines recorded in one Proton build
BUCKET = "steamapprun_pipeline_cache.eb3c3503f5dca012/steam_pipeline_cache.foz"


def foz(graphics, compute=(), layouts=()):
    """A Fossilize archive of these pipelines (numbers): tag and hash in hex, then size, format
    (1: uncompressed), CRC and size uncompressed, then the content."""
    entries = [(4, 99)] + [(6, n) for n in graphics] + [(7, n) for n in compute] + [(3, n) for n in layouts]
    return b"\x81FOSSILIZEDB\0\0\0\x06" + b"".join(b"%024x%016x" % entry + struct.pack("<4I", 2, 1, 0, 2) + b"{}" for entry in entries)


class PrecacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.steam = root / "Steam"
        self.proc = root / "proc"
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
            'printf "%%b" "$FAKE_REPORT" >&2\n'
            'if [ -n "$FAKE_TRIGGER" ]; then printf "%%s" "$FAKE_TRIGGER_VALUE" > "$FAKE_TRIGGER"; sleep 2; fi\n'
            'exit "$FAKE_EXIT"\n' % self.calls)
        self.replayer.chmod(0o755)
        self.env = patch.dict(os.environ, {
            "STEAMAC_PROC_ROOT": str(self.proc),
            "STEAMAC_STEAM_ROOT": str(self.steam), "STEAMAC_GFX_STATE": str(root / "state"),
            "STEAMAC_CGROUP_ROOT": str(self.cgroup), "STEAMAC_REPLAYER": str(self.replayer),
            "XDG_RUNTIME_DIR": str(self.runtime), "FAKE_REPORT": "", "FAKE_TRIGGER": "", "FAKE_EXIT": "0"})
        self.env.start()
        announce = patch.object(precache, "ANNOUNCE_SECONDS", 0)
        announce.start()
        self.addCleanup(announce.stop)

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

    def done(self, appid):
        return precache.load_state().get(appid, {}).get("done", False)

    def ranges(self, option="--graphics-pipeline-range"):
        """The range of every replay so far."""
        calls = [call.split() for call in self.replayed()]
        return [tuple(int(n) for n in c[c.index(option) + 1:c.index(option) + 3]) for c in calls]

    def replayed(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_replays_swarm_bucket_and_local_archives_but_not_steam_bookkeeping(self):
        bucket = "steamapprun_pipeline_cache.eb3c3503f5dca012"
        keep = [self.foz("2005010", f"{bucket}/steam_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapp_pipeline_cache.foz"),
                self.foz("2005010", f"{bucket}/steamapprun_pipeline_cache.db21f0fa1ed10133.1.foz")]
        self.foz("2005010", f"{bucket}/replay_cache.f7b3a89b2429379793aee7648453506a.foz")
        self.foz("2005010", f"{bucket}/steam_pipeline_cache_whitelist.foz")
        self.assertTrue(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        self.assertEqual(sorted(a for a in call.split() if a.endswith(".foz")), sorted(map(str, keep)))

    def test_the_general_archive_is_left_to_steam(self):
        self.foz("284160", "steam_pipeline_cache.foz", foz(range(1, 11)))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])
        own = self.foz("284160", "steamapprun_pipeline_cache.bb.1.foz", foz([20]))
        self.assertTrue(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        self.assertEqual(call.split()[-1], str(own))
        self.assertNotIn("/fozpipelinesv6/steam_pipeline_cache.foz", call)
        self.assertEqual(self.ranges(), [(0, 1)])

    def test_unchanged_archives_are_not_replayed_again_until_one_changes(self):
        p = self.foz("2005010", BUCKET)
        self.foz("894020", BUCKET)
        state = precache.load_state()
        precache.run_once(state)
        self.assertEqual(len(self.replayed()), 2)
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 2)
        p.write_bytes(b"grown by a download")
        precache.run_once(precache.load_state())
        self.assertEqual(len(self.replayed()), 3)
        self.assertIn("2005010", self.replayed()[-1])

    def test_steam_replay_has_priority(self):
        self.foz("1174180", BUCKET)
        comm = self.proc / "123" / "comm"
        comm.parent.mkdir(parents=True)
        comm.write_text("fossilize_repla\n")
        state = {}
        self.assertFalse(precache.run_once(state))
        self.assertFalse(state)
        self.assertFalse(self.calls.exists())
        self.assertTrue(precache.pause_reason("1174180", True))
        comm.write_text("fossilize-repla\n")
        self.assertTrue(precache.run_once(state))
        self.assertIn("1174180", state)

    def test_gptk_pauses_own_replay_until_exit(self):
        self.foz("284160", BUCKET)
        scope = self.scope(284160, procs="123\n456\n")
        env = self.proc / "456" / "environ"
        env.parent.mkdir(parents=True)
        env.write_bytes(b"X=1\0STEAMAC_GPTK_RUN=1\0Y=2\0")
        state = {}
        self.assertFalse(precache.run_once(state))
        self.assertFalse(self.calls.exists())
        self.assertFalse(state)
        (scope / "cgroup.procs").write_text("")
        self.assertTrue(precache.run_once(state))
        self.assertIn("284160", state)

    def test_gptk_marker_must_match_exactly(self):
        self.scope(284160)
        env = self.proc / "123" / "environ"
        env.parent.mkdir(parents=True)
        env.write_bytes(b"XSTEAMAC_GPTK_RUN=1\0STEAMAC_GPTK_RUN=10\0")
        self.assertIsNone(precache.pause_reason("284160", True))
        env.write_bytes(b"STEAMAC_GPTK_RUN=1\0")
        self.assertIn("GPTK", precache.pause_reason("284160", True))

    def test_gptk_marker_yields_to_vulkan_evidence(self):
        self.scope(284160)
        pid = self.proc / "123"
        pid.mkdir(parents=True)
        (pid / "environ").write_bytes(b"STEAMAC_GPTK_RUN=1\0")
        (pid / "maps").write_text("/lib/winevulkan.so\n/lib/libvulkan_virtio.so\n")
        with patch.object(precache, "uses_gptk", side_effect=AssertionError):
            self.assertIsNone(precache.pause_reason("284160", True))

    def test_steam_scopes_are_not_games(self):
        self.scope(0)
        self.scope(769)
        self.scope(2005010, procs="")
        self.assertEqual(precache.games_running(), set())
        self.scope(2005010)
        self.assertEqual(precache.games_running(), {"2005010"})

    def test_a_driver_update_replays_every_title_again(self):
        self.foz("2005010", BUCKET)
        self.foz("894020", BUCKET)
        self.assertTrue(precache.run_once(precache.load_state(), "aa"))
        self.assertTrue(precache.run_once(precache.load_state(), "aa"))
        self.assertEqual(len(self.replayed()), 2)
        self.assertTrue(precache.run_once(precache.load_state(), "bb"))
        self.assertEqual(len(self.replayed()), 4)
        self.assertTrue(precache.run_once(precache.load_state(), "bb"))
        self.assertEqual(len(self.replayed()), 4)

    def test_titles_played_last_come_first(self):
        for appid, mtime in [("730", 100), ("2005010", 300), ("894020", 200)]:
            os.utime(self.foz(appid, BUCKET), (mtime, mtime))
        self.assertTrue(precache.run_once(precache.load_state()))
        order = [next(a for a in ("730", "2005010", "894020") if f"/{a}/" in call) for call in self.replayed()]
        self.assertEqual(order, ["2005010", "894020", "730"])

    def test_a_running_game_gets_its_own_pipelines_and_only_those(self):
        self.foz("2005010", BUCKET)
        self.foz("894020", BUCKET)
        self.scope(2005010)
        self.assertFalse(precache.run_once(precache.load_state()))
        (call,) = self.replayed()
        self.assertIn("/2005010/", call)
        self.assertEqual(list(precache.load_state()), ["2005010"])
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def test_the_replay_of_a_game_that_starts_goes_on_beside_it(self):
        self.foz("2005010", BUCKET)
        procs = self.scope(2005010, procs="") / "cgroup.procs"
        with patch.dict(os.environ, FAKE_TRIGGER=str(procs), FAKE_TRIGGER_VALUE="123\n"), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertFalse(self.done("2005010"))
        procs.write_text("123\n")
        with patch.object(precache.os, "cpu_count", return_value=8):
            precache.run_once(precache.load_state())
        self.assertIn("--num-threads 4 ", self.replayed()[-1])
        self.assertTrue(self.done("2005010"))

    def test_gptk_marker_appearing_after_prefix_setup_stops_replay(self):
        self.scope(2005010)
        env = self.proc / "123" / "environ"
        env.parent.mkdir(parents=True)
        self.interrupt_replay(env, "STEAMAC_GPTK_RUN=1", finished=False)

    def test_metal_replay_waits_for_exit(self):
        self.foz("2005010", BUCKET)
        scope = self.scope(2005010, "123\n456\n")
        maps = self.proc / "456" / "maps"
        maps.parent.mkdir(parents=True)
        state = {}
        for bridge in ("nptunix.so", "winemetal.so"):
            maps.write_text(f"1000-2000 r-xp 0 00:01 1 /Steam Library/aarch64-unix/{bridge}\n")
            self.assertFalse(precache.run_once(state))
            self.assertEqual(self.replayed(), [])
            self.assertEqual(state, {})
        (scope / "cgroup.procs").write_text("")
        self.assertTrue(precache.run_once(state))
        self.assertTrue(state["2005010"]["done"])
        self.assertEqual(len(self.replayed()), 1)

    def test_tool_mapping_alone_never_blocks_idle_or_live_replay(self):
        config = self.steam / "config/config.vdf"
        config.parent.mkdir(parents=True, exist_ok=True)
        self.foz("284160", BUCKET)
        self.foz("1167630", BUCKET)
        (self.proc / "123").mkdir(parents=True)
        maps = self.proc / "123/maps"
        for tool in ("steamac_dxmt_arm64ec", "steamac_dxmt_x86_64", "steamac_d3dmetal_test"):
            config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { '
                              '"CompatToolMapping" { "284160" { "name" "' + tool + '" } } } } } }')
            self.assertEqual(len(precache.pending({}, "")), 2)
            scope = self.scope(284160)
            maps.write_text("")
            self.assertIsNone(precache.pause_reason("284160", True))
            maps.write_text("/path/winemetal.so\n")
            self.assertTrue(precache.pause_reason("284160", True))
            maps.write_text("/path/winevulkan.so\n/usr/lib/libvulkan_virtio.so\n")
            self.assertIsNone(precache.pause_reason("284160", True))
            self.assertIn("284160", [t[0] for t in precache.pending({}, "", {"284160"})])
            (scope / "cgroup.procs").write_text("")
            self.assertIsNone(precache.pause_reason("284160", True))
        config.write_text('"InstallConfigStore" {}')
        self.assertEqual(len(precache.pending({}, "")), 2)

    def test_neptune_d3d12_and_vulkan_helper(self):
        config = self.steam / "config/config.vdf"
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text('"InstallConfigStore" { "Software" { "Valve" { "Steam" { '
                          '"CompatToolMapping" { "1091500" { "name" "steamac_d3dmetal_test" } } } } } }')
        self.scope(1091500, "123\n456\n")
        for pid in ("123", "456"):
            (self.proc / pid).mkdir(parents=True, exist_ok=True)
        vk = "/path/winevulkan.dll\n/path/winevulkan.so\n/usr/lib/libvulkan_virtio.so\n"
        game = self.proc / "123/maps"
        helper = self.proc / "456/maps"
        helper.write_text("/usr/lib/libvulkan_virtio.so\n")
        for bridge, client in (("nptunix.so", "d3d12.dll"),
                               ("nptunix.so", "npt-x64-d3d12.dll"),
                               ("nptunix-arm64.so", "npt-arm64-d3d12.dll")):
            game.write_text(f"/path/{bridge}\n/path/{client}\n" + vk)
            self.assertTrue(precache.pause_reason("1091500", True))
            self.assertEqual(precache.graphics_path(["123"]), "metal")
        helper.write_text(vk)
        self.assertIsNone(precache.pause_reason("1091500", True))
        marker = "1000-2000 ---p 00000000 00:01 123 /memfd:fx-venus-submit-v1 (deleted)\n"
        helper.write_text(vk + marker)
        self.assertTrue(precache.pause_reason("1091500", True))
        helper.write_text(vk + marker.replace("---p", "r--p"))
        self.assertIsNone(precache.pause_reason("1091500", True))
        helper.write_text("")
        game.write_text("/path/winemetal.so\n/path/d3d12.dll\n" + vk)
        self.assertIsNone(precache.pause_reason("1091500", True))

    def test_vulkan_or_unknown_keeps_own_replay(self):
        self.scope(2005010, "123\n456\n")
        for pid in ("123", "456"):
            (self.proc / pid).mkdir(parents=True)
        maps = self.proc / "123" / "maps"
        maps.write_text("/path/nptunix.so.old\n/path/notwinemetal.so\n")
        self.assertIsNone(precache.pause_reason("2005010", True))
        maps.write_text("/path/winemetal.so\n")
        other = self.proc / "456" / "maps"
        other.write_text("/usr/lib/libvulkan_virtio.so\n")
        self.assertTrue(precache.pause_reason("2005010", True))  # Wine desktop helper.
        other.write_text("/usr/lib/libvulkan_virtio.so\n/path/winevulkan.so\n")
        self.assertIsNone(precache.pause_reason("2005010", True))
        other.write_text("")
        maps.write_text("/path/nptunix.so\n/usr/lib/libvulkan_virtio.so\n")
        self.assertIsNone(precache.pause_reason("2005010", True))
        maps.write_text("/path/winemetal.so\n")
        other.unlink()
        other.mkdir()  # Unreadable as a file.
        self.assertIsNone(precache.pause_reason("2005010", True))

    def test_metal_bridge_loaded_during_replay_stops_and_retries(self):
        self.scope(2005010)
        maps = self.proc / "123" / "maps"
        maps.parent.mkdir(parents=True)
        self.interrupt_replay(maps, "/path/nptunix.so\n", finished=False)

    def test_another_game_stops_the_replay_beside_a_game(self):
        self.foz("2005010", BUCKET)
        self.scope(2005010)
        self.interrupt_replay(self.scope(1167630, procs="") / "cgroup.procs", "123\n", finished=False)

    def test_nothing_replays_while_a_game_runs(self):
        self.foz("2005010", BUCKET)
        self.scope(1167630)
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])

    def interrupt_replay(self, trigger, value, finished=True):
        self.foz("2005010", BUCKET)
        with patch.dict(os.environ, FAKE_TRIGGER=str(trigger), FAKE_TRIGGER_VALUE=value), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.assertFalse(self.done("2005010"))
        self.assertEqual(precache.run_once(precache.load_state()), finished)
        self.assertTrue(self.done("2005010"))
        self.assertEqual(len(self.replayed()), 2)

    def test_a_game_starting_stops_the_replay_even_if_the_game_exits_during_stop(self):
        self.interrupt_replay(self.scope(1167630, procs="") / "cgroup.procs", "123\n")

    def test_pressure_stops_the_replay_even_if_the_host_releases_it_during_stop(self):
        self.interrupt_replay(self.pressure, str(time.monotonic_ns() + 35_000_000_000))

    def test_active_pressure_blocks_replay_until_normal(self):
        self.foz("2005010", BUCKET)
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.assertEqual(self.replayed(), [])
        self.assertEqual(precache.load_state(), {})
        self.pressure.unlink()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_expires_without_a_normal_message(self):
        self.foz("2005010", BUCKET)
        deadline = time.monotonic_ns() + 35_000_000_000
        self.pressure.write_text(str(deadline))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline - 1):
            self.assertFalse(precache.run_once(precache.load_state()))
        with patch.object(precache.time, "monotonic_ns", return_value=deadline):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_pressure_does_not_carry_to_a_fresh_runtime_directory(self):
        self.foz("2005010", BUCKET)
        self.pressure.write_text(str(time.monotonic_ns() + 35_000_000_000))
        self.assertFalse(precache.run_once(precache.load_state()))
        self.runtime.rename(self.runtime.with_name("old-runtime"))
        self.runtime.mkdir()
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertIn("2005010", precache.load_state())

    def test_replay_failure_without_pressure_is_remembered(self):
        self.foz("2005010", BUCKET)
        with patch.dict(os.environ, FAKE_EXIT="1"):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)

    def interrupted(self):
        """run_once() with a replay that host memory pressure stops."""
        value = str(time.monotonic_ns() + 35_000_000_000)
        with patch.dict(os.environ, FAKE_TRIGGER=str(self.pressure), FAKE_TRIGGER_VALUE=value), \
             patch.object(precache, "POLL_SECONDS", 0.05):
            self.assertFalse(precache.run_once(precache.load_state()))
        self.pressure.unlink(missing_ok=True)

    def test_a_stopped_replay_goes_on_where_it_was(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        with patch.object(precache, "CHUNK", 4):
            real, calls = precache.replay, []

            def stop_the_second(*args, **kwargs):
                calls.append(args)
                return False if len(calls) == 2 else real(*args, **kwargs)
            with patch.object(precache, "replay", stop_the_second):
                self.assertFalse(precache.run_once(precache.load_state()))
            self.assertEqual(self.ranges(), [(0, 4)])
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges(), [(0, 4), (4, 8), (8, 10)])
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 3)

    def mark(self, name):
        path = Path(self.tmp.name) / "state" / name
        path.parent.mkdir(exist_ok=True)
        path.touch()
        return path

    def test_cleared_shaders_are_replayed_from_the_start(self):
        self.foz("284160", BUCKET, foz([1]))
        self.foz("2005010", BUCKET, foz([2]))
        state = precache.load_state()
        self.assertTrue(precache.run_once(state))
        self.assertEqual(len(self.replayed()), 2)
        mark = self.mark("shader-precache-cleared.2005010")
        self.assertTrue(precache.run_once(state))
        self.assertEqual(len(self.replayed()), 3)
        self.assertIn("/2005010/", self.replayed()[-1])
        self.assertFalse(mark.exists())
        mark = self.mark("shader-precache-cleared.0")
        self.assertTrue(precache.run_once(precache.load_state()))  # also after a restart
        self.assertEqual(len(self.replayed()), 5)
        self.assertFalse(mark.exists())
        self.assertTrue(self.done("284160") and self.done("2005010"))
        self.mark("shader-precache-cleared.730")  # nothing is known of it
        self.assertTrue(precache.run_once(state))
        self.assertEqual(len(self.replayed()), 5)

    def test_clearing_stops_the_replay_that_runs(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        mark = Path(self.tmp.name) / "state/shader-precache-cleared.284160"
        with patch.object(precache, "CHUNK", 4), patch.object(precache, "POLL_SECONDS", 0.05):
            state = precache.load_state()
            real, calls = precache.replay, []

            def clear_in_the_second(*args, **kwargs):
                calls.append(args)
                trigger = str(mark) if len(calls) == 2 else ""
                with patch.dict(os.environ, FAKE_TRIGGER=trigger):
                    return real(*args, **kwargs)
            with patch.object(precache, "replay", clear_in_the_second):
                self.assertFalse(precache.run_once(state))
            mark.touch()  # the stand-in removes its trigger when it is stopped
            self.assertEqual(state["284160"]["next"], 4)
            self.assertTrue(precache.run_once(state))
        self.assertEqual(self.ranges(), [(0, 4), (4, 8), (0, 4), (4, 8), (8, 10)])

    def test_turned_off_nothing_is_replayed_and_the_place_is_kept(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        off = Path(self.tmp.name) / "state/shader-precache-off"
        with patch.object(precache, "CHUNK", 4), patch.object(precache, "POLL_SECONDS", 0.05):
            state = precache.load_state()
            real, calls = precache.replay, []

            def turn_off_in_the_second(*args, **kwargs):
                calls.append(args)
                trigger = str(off) if len(calls) == 2 else ""
                with patch.dict(os.environ, FAKE_TRIGGER=trigger):
                    return real(*args, **kwargs)
            with patch.object(precache, "replay", turn_off_in_the_second):
                self.assertFalse(precache.run_once(state))
            off.touch()
            self.assertFalse(precache.run_once(precache.load_state()))
            self.scope(284160)  # not beside its game either
            self.assertFalse(precache.run_once(precache.load_state()))
            self.assertEqual(self.ranges(), [(0, 4), (4, 8)])
            self.assertFalse((self.runtime / "steamac-shader-precache").exists())
            self.scope(284160, procs="")
            off.unlink()
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges()[2:], [(4, 8), (8, 10)])

    def test_pressure_again_and_again_still_reaches_the_end(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        with patch.object(precache, "CHUNK", 4):
            for _ in range(3):
                self.interrupted()  # nothing is lost but the chunk that was stopped
            self.assertEqual(self.ranges(), [(0, 4)] * 3)
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges()[3:], [(0, 4), (4, 8), (8, 10)])

    def test_the_progress_is_reported_while_a_title_is_replayed(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        progress, seen = self.runtime / "steamac-shader-precache", []
        real = precache.report

        def note(*args):
            real(*args)
            seen.append(progress.read_text() if progress.exists() else None)
        report = "".join(f"Fossilize INFO:    {line}\\n" for line in (
            "Compile graphics 1 / 4, skipped 1, cached 1", "Compile compute 0 / 0, skipped 0, cached 0",
            "Clean crashes 0", "Compile graphics 2 / 4, skipped 1, cached 1", "Clean crashes 0"))
        with patch.object(precache, "CHUNK", 4), patch.object(precache, "report", note), \
             patch.dict(os.environ, FAKE_REPORT=report):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(seen, ["284160 0 10", "284160 0 10", "284160 3 10", "284160 4 10", "284160 7 10",
                                "284160 8 10", "284160 10 10", None])
        self.assertFalse(progress.exists())
        self.foz("894020", BUCKET, foz([1]))
        self.interrupted()
        self.assertFalse(progress.exists())

    def test_every_kind_of_pipeline_is_replayed_once(self):
        self.foz("284160", BUCKET, foz(range(1, 8), compute=range(1, 4)))
        with patch.object(precache, "CHUNK", 5):
            self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges(), [(0, 5), (5, 7)])
        self.assertEqual(self.ranges("--compute-pipeline-range"), [(0, 3), (0, 0)])
        self.assertEqual(self.ranges("--raytracing-pipeline-range"), [(0, 0), (0, 0)])

    def test_a_new_pipeline_of_the_game_does_not_replay_the_title_again(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        self.foz("284160", "steamapprun_pipeline_cache.bb.1.foz", foz([5, 20]))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges(), [(0, 11)])  # 5 is in both
        self.foz("284160", "steamapprun_pipeline_cache.bb.1.foz", foz([5, 20, 21]))
        self.foz("284160", "steamapprun_pipeline_cache.bb.2.foz", foz([22]))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(len(self.replayed()), 1)
        self.foz("284160", BUCKET, foz(range(1, 15)))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges()[1:], [(0, 17)])

    def test_layouts_the_game_recorded_replay_the_title_once_it_has_ended(self):
        def run():
            precache.run_once(precache.load_state())
            return len(self.replayed())
        run_1 = "steamapprun_pipeline_cache.bb.1.foz"
        self.foz("284160", BUCKET, foz(range(1, 11)))
        self.assertEqual(run(), 1)
        self.scope(284160)
        self.foz("284160", run_1, foz([20], layouts=[1]))
        self.assertEqual(run(), 1)  # the game still runs
        self.scope(284160, procs="")
        self.assertEqual(run(), 2)
        self.assertEqual(self.ranges()[-1], (0, 11))
        self.assertEqual(run(), 2)
        self.foz("284160", run_1, foz([20, 21], layouts=[1]))  # a new pipeline with a known layout
        self.assertEqual(run(), 2)
        self.foz("284160", run_1.replace(".1.", ".2."), foz([22], layouts=[1, 2]))
        self.assertEqual(run(), 3)
        # Steam merges what the runs recorded
        for n in 1, 2:
            (self.steam / "steamapps/shadercache/284160/fozpipelinesv6" / run_1.replace(".1.", f".{n}.")).unlink()
        self.foz("284160", BUCKET.replace("steam_pipeline", "steamapp_pipeline"), foz([20, 21, 22], layouts=[1, 2]))
        self.assertEqual(run(), 3)

    def test_layouts_recorded_during_a_replay_replay_the_title_again(self):
        self.foz("284160", BUCKET, foz(range(1, 11)))
        with patch.object(precache, "CHUNK", 8):
            real, calls = precache.replay, []

            def record_in_the_first(*args, **kwargs):
                calls.append(args)
                if len(calls) == 1:
                    self.foz("284160", "steamapprun_pipeline_cache.bb.1.foz", foz([1], layouts=[1]))
                    return real(*args, **kwargs) and False
                return real(*args, **kwargs)
            with patch.object(precache, "replay", record_in_the_first):
                self.assertFalse(precache.run_once(precache.load_state()))
                self.assertTrue(precache.run_once(precache.load_state()))
                self.assertTrue(precache.run_once(precache.load_state()))
                self.assertTrue(precache.run_once(precache.load_state()))
        self.assertTrue(self.done("284160"))
        self.assertLessEqual(len(calls), 5)

    def test_the_room_at_the_end_of_an_archive_being_recorded_is_skipped(self):
        self.foz("284160", "steamapprun_pipeline_cache.bb.1.foz", foz([1, 2]) + bytes(4096))
        self.assertTrue(precache.run_once(precache.load_state()))
        self.assertEqual(self.ranges(), [(0, 2)])



if __name__ == "__main__":
    unittest.main()
