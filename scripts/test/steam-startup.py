#!/usr/bin/env python3
"""macOS, real Steam library, no game required at runtime. Quit SteamOS first.

python3 scripts/test/steam-startup.py work/out/steamos.img 'work/out/dist/FX Steam Launcher.app' --online

Requires an APFS disk with a signed-in Deck client and CS2's installed
SteamSwarm Vulkan archive. Boots clones only. Steam goes online and may
download data. Don't use the VM windows. Compare cold starts without and
with that archive, then restart the latter with warm host caches.
Optional --previous APP boots an earlier release offline before cloning.
Output is JSON lines. All sizes are MiB. VM,
Metal, malloc and guest counters overlap; do not sum them. --max-mib sets
a regression ceiling on the VM process's lifetime high water at startup.
"""
import argparse
import ctypes
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time


LIBC = ctypes.CDLL(None, use_errno=True)
CMDLINE = ('console=hvc0 loglevel=4 rootwait systemd.run="/usr/bin/mount -t virtiofs macshare /mnt" '
           'systemd.run="/usr/bin/python3 /mnt/observe.py" systemd.run_success_action=none '
           'systemd.run_failure_action=poweroff')


def clone(source, target):
    # cp -c can silently fall back to copying an entire sparse disk.
    with source.open('rb') as disk:
        fcntl.flock(disk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if LIBC.clonefile(os.fsencode(source), os.fsencode(target), 0):
            raise OSError(ctypes.get_errno(), 'cannot clone disk; use the same APFS volume')


def usage(pid):
    # Darwin sys/resource.h, rusage_info_v4: 16-byte UUID then uint64_t fields.
    info = (ctypes.c_uint64 * 64)()
    if LIBC.proc_pid_rusage(pid, 4, ctypes.byref(info)) == 0:
        return info[9] >> 20, info[30] >> 20  # phys_footprint, lifetime_max_phys_footprint
    return None


def processes():
    output = subprocess.check_output(['/bin/ps', '-A', '-o', 'pid=,ppid=,comm='], text=True)
    for line in output.splitlines():
        pid, parent, command = line.split(None, 2)
        yield int(pid), int(parent), os.path.basename(command)


def emit(name, **fields):
    print(json.dumps(dict(run=name, **fields)), flush=True)


def complete_lines(file):
    while True:
        offset = file.tell()
        line = file.readline()
        if not line.endswith(b'\n'):
            file.seek(offset)
            return
        yield line


def boot(app, disk, home, name, seconds, domain, layer=None):
    out = disk.parent / name
    share = out / 'share'
    share.mkdir(parents=True)
    home.mkdir(exist_ok=True)
    shutil.copyfile(Path(__file__).with_name('steam-startup-guest.py'), share / 'observe.py')
    if name == 'control':
        (share / 'without-archive').touch()
    contents = app / 'Contents'
    version = plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleShortVersionString']
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), STEAMAC_SENTRY='0',
               STEAMAC_DEFAULTS_DOMAIN=domain, STEAMAC_SHADER_STORE_DIR=str(home / 'shaders'),
               STEAMAC_GAME_STATS_FILE=str(home / 'stats.json'))
    args = [contents / 'MacOS/steamac-vm', '--disk', disk, '--disk', str(layer or contents / 'Resources/steamac-layer.img') + ':ro',
            '--cmdline', CMDLINE, '--no-ssh', '--share', share, '--no-share-library', '--no-gamepad',
            '--no-crash-reports', '--display', '1280x800', '--perf-stats', '--steam-client', 'deck',
            '--vulkan-driver', 'kosmickrisp', '--frame-dump', out / 'frame.png',
            '-AppleLanguages', '(en)', '-AppleLocale', 'en_US']
    if name == 'previous':
        args.append('--no-net')
    existing = {pid for pid, _, cmd in processes() if cmd == 'MTLCompilerService'}
    emit(name, version=version)
    start = time.monotonic()
    ready = None
    readers = set()
    isolated_readers = set()
    budgets = {}
    peak = installed = staged = cached = compiler = 0
    isolated = False
    logfile = out / 'vm.log'
    with logfile.open('wb') as log, logfile.open('rb') as reader:
        vm = subprocess.Popen(args, env=env, stdout=log, stderr=subprocess.STDOUT)
        try:
            with (share / 'guest.jsonl').open('a+b') as guest:
                guest.seek(0)
                while vm.poll() is None:
                    elapsed = round(time.monotonic() - start, 2)
                    for raw in complete_lines(reader):
                        line = raw.decode(errors='replace')
                        if 'before Metal initialises' in line and str(home) in line:
                            isolated = True
                        if 'progress: ready 100%' in line and ready is None:
                            ready = elapsed
                            emit(name, ready=ready)
                        if 'memory: t=' in line:
                            fields = dict(re.findall(r'(kk-pending|kk-compiled|metal-allocated|malloc-in-use|host-pressure|host-swap-used)=(\w+)', line))
                            emit(name, t=elapsed, **fields)
                            if fields.get('host-pressure') == 'critical':
                                raise RuntimeError('critical host pressure; stopping')
                        if 'perf: flush n=' in line and ready is not None:
                            emit(name, t=elapsed, flush=line.split('perf: flush ')[1].split(' copy')[0])
                    if ready is None and elapsed > 90:
                        raise RuntimeError('Steam not ready in 90s')
                    services = 0
                    current = None
                    for pid, parent, cmd in processes():
                        if cmd == 'steamac-vm' and parent == vm.pid:
                            current = usage(pid)
                        if cmd == 'MTLCompilerService' and pid not in existing:
                            stats = usage(pid)
                            if stats:
                                services += stats[0]
                    compiler = max(compiler, services)
                    if current:
                        peak = max(peak, current[1])
                    for raw in complete_lines(guest):
                        row = json.loads(raw)
                        readers.update(row.get('io', {}).get('archive_readers', []))
                        isolated_readers.update(row.get('io', {}).get('isolated_readers', []))
                        for key in ('replay_high', 'client_high', 'precache_high'):
                            if key in row:
                                budgets[key] = row[key]
                        installed = max(installed, row['installed'])
                        staged = max(staged, row['staged'])
                        cached = max(cached, row['Cached'])
                        emit(name, t=elapsed, vm=current[0] if current else None, new_mtl_services=services, **row)
                    if ready is not None and elapsed - ready >= seconds:
                        break
                    time.sleep(1)
                else:
                    raise RuntimeError(f'{name}: VM exited before observation completed')
        finally:
            if vm.poll() is None:
                vm.send_signal(signal.SIGTERM)  # supervisor requests guest poweroff
                try:
                    vm.wait(timeout=60)
                except subprocess.TimeoutExpired:
                    vm.send_signal(signal.SIGTERM)
                    vm.wait(timeout=15)
            powered_off = any(b'Reached target System Power Off' in re.sub(rb'\x1b\[[\d;]*m', b'', line)
                              for line in reader)
    if vm.returncode or not powered_off:
        raise RuntimeError(f'{name}: unclean shutdown (exit={vm.returncode}, poweroff={powered_off})')
    if not peak or not cached or (name != 'previous' and not isolated):
        raise RuntimeError(f'{name}: missing VM/guest metrics or Metal cache isolation')
    emit(name, peak=peak, installed_peak=installed, staged_peak=staged, cached_peak=cached,
         new_mtl_services_peak=compiler, readers=sorted(readers), isolated_readers=sorted(isolated_readers), **budgets)
    if layer and (budgets.get('client_high') != 'max' or budgets.get('replay_high') in (None, 'max')
                  or budgets.get('precache_high') == 'max'):
        raise RuntimeError(f'{name}: missing replay budget or Steam UI throttled: {budgets}')
    if name == 'control' and installed:
        raise RuntimeError('Steam restored the missing archive during the control run')
    if name == 'cold' and not installed:
        raise RuntimeError('Steam did not read the CS2 archive; replay not reproduced')
    if name == 'cold' and layer:
        if 'fossilize_replay' not in isolated_readers:
            raise RuntimeError('Steam replay was not observed reading in its own memory cgroup')
        if installed > 2048:
            raise RuntimeError(f'Steam kept {installed} MiB of the archive resident (expected <= 2 GiB)')
    return peak


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('disk', type=Path)
    parser.add_argument('app', type=Path)
    parser.add_argument('--previous', type=Path)
    parser.add_argument('--layer', type=Path, help='test a replacement guest layer and require replay isolation')
    parser.add_argument('--online', action='store_true', required=True, help='allow Steam to connect on the copies')
    parser.add_argument('--max-mib', type=int)
    args = parser.parse_args()
    if any(cmd == 'steamac-vm' for _, _, cmd in processes()):
        parser.error('quit SteamOS before running the test')
    disk = args.disk.resolve()
    with tempfile.TemporaryDirectory(prefix='steam-startup-', dir=disk.parent) as tmp:
        root = Path(tmp)
        domain = 'es.fxgam.repro.' + root.name
        base = root / 'base.img'
        clone(disk, base)
        # Select the launcher's temporary Metal path on versions supporting it.
        os_version = subprocess.check_output(['/usr/bin/swift', '-e', 'import Foundation; print(ProcessInfo.processInfo.operatingSystemVersionString)'], text=True).strip()
        settings = dict(retinaResolution=True, superResolution=True, wmtr=True, shareClipboard=False,
                        shareGameStats=False, checkForUpdates=False, streamingHost=False,
                        shaderStoreRemovedLegacyMesaCache=True, metalCompilerCacheDeniedOS=os_version)
        subprocess.run(['/usr/bin/defaults', 'import', domain, '-'], input=plistlib.dumps(settings), check=True)
        try:
            if args.previous:
                boot(args.previous, base, root / 'home', 'previous', 8, domain)
                shutil.copytree(root / 'home' / 'shaders', root / 'control-home' / 'shaders')
            control = root / 'control.img'
            clone(base, control)
            boot(args.app, control, root / 'control-home', 'control', 32, domain, args.layer)
            control.unlink()
            peak = boot(args.app, base, root / 'home', 'cold', 32, domain, args.layer)
            boot(args.app, base, root / 'home', 'warm', 32, domain, args.layer)
            if args.max_mib is not None and peak > args.max_mib:
                raise SystemExit(f'cold startup peaked at {peak} MiB, exceeds {args.max_mib} MiB')
        finally:
            subprocess.run(['/usr/bin/defaults', 'delete', domain], check=True)


if __name__ == '__main__':
    main()
