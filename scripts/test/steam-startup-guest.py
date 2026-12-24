#!/usr/bin/python3
"""Run only on the disposable disk made by steam-startup.py, before Steam starts."""
import json
from pathlib import Path
import os
import subprocess
import time


STEAM = Path('/home/steamos/.local/share/Steam')
CACHE = STEAM / 'steamapps/shadercache/730'
FOZ = 'fozpipelinesv6/steam_pipeline_cache.foz'


def resident(path):
    # fincore queries residency without faulting in the data. A preallocated
    # download has its final size even before Steam has written any chunks.
    if not path.is_file():
        return 0
    result = subprocess.run(['fincore', '-bnro', 'RES', path], capture_output=True)
    if result.returncode and not path.exists():  # renamed on commit
        return 0
    result.check_returncode()
    return int(result.stdout) >> 20


def io_sample(previous):
    current = {}
    busiest = (0, 0, 'idle')
    readers = set()
    isolated = set()
    for path in Path('/proc').glob('[0-9]*/io'):
        try:
            data = dict(line.split(': ') for line in path.read_text().splitlines())
            io = int(data['read_bytes']), int(data['write_bytes'])
            current[path] = io
            old = previous.get(path, (0, 0))
            delta = (io[0] - old[0], io[1] - old[1])
            if sum(delta) > sum(busiest[:2]):
                busiest = (*delta, (path.parent / 'comm').read_text().strip())
            if delta[0] >= 1 << 20:
                exe = os.readlink(path.parent / 'exe')
                for fd in (path.parent / 'fd').iterdir():
                    try:
                        if os.readlink(fd) == str(CACHE / FOZ):
                            readers.add(os.path.basename(exe))
                            group = (path.parent / 'cgroup').read_text().strip()
                            if group.endswith('/steam.service/replay'):
                                isolated.add(os.path.basename(exe))
                            break
                    except FileNotFoundError:
                        continue
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
    read, written, name = busiest
    return current, dict(process=name, read=read >> 20, written=written >> 20,
                         archive_readers=sorted(readers), isolated_readers=sorted(isolated))


def sample() -> dict:
    mem = {}
    for line in Path('/proc/meminfo').read_text().splitlines():
        key, value = line.split(':')
        if key in ('MemFree', 'Cached', 'AnonPages', 'Shmem', 'Dirty'):
            mem[key] = int(value.split()[0]) >> 10
    session = Path('/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/session.slice')
    replay = session / 'steam.service/replay'
    for name, group in [('replay', replay), ('client', session / 'steam.service/client'),
                        ('precache', session / 'steamac-shader-precache.service')]:
        try:
            mem[name + '_high'] = (group / 'memory.high').read_text().strip()
            if name == 'replay':
                mem['replay_mib'] = int((group / 'memory.current').read_text()) >> 20
        except FileNotFoundError:  # before service startup or across Steam restarts
            continue
    return dict(**mem, installed=resident(CACHE / FOZ), staged=resident(CACHE / 'downloads' / FOZ))


def main():
    if not (CACHE / FOZ).is_file():
        raise SystemExit('Missing installed CS2 SteamSwarm archive')
    if Path('/mnt/without-archive').exists():
        # Only the negative control: leave Steam's download and metadata alone.
        (CACHE / FOZ).rename(STEAM / '.startup-control.foz')
    previous = {}
    with Path('/mnt/guest.jsonl').open('w', buffering=1) as out:
        print(json.dumps(sample()), file=out)
        subprocess.run(['systemctl', '--no-block', 'start', 'graphical.target'], check=True)
        while True:
            time.sleep(1)
            row = sample()
            previous, row['io'] = io_sample(previous)
            print(json.dumps(row), file=out)


if __name__ == '__main__':
    main()
