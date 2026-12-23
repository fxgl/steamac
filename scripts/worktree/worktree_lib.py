"""Shared code of the worktree pool: free worktrees are reused instead of created and deleted.

A worktree keeps its path for life. `work/` holds absolute paths (meson and cargo build directories,
venvs, pkg-config prefixes such as `prefix=<worktree>/work/out/host`), so a renamed worktree would build
from, and install into, another tree. A released worktree therefore stays where it is, with a detached
HEAD and a free mark in its git admin directory; the next task switches it to its branch by rewriting only
the files that differ, and its `work/` builds stay usable. All pool operations run under one file lock.
"""
from __future__ import annotations

import ctypes
import fcntl
import glob
import os
import subprocess
import sys
from dataclasses import dataclass

CLONE_NOFOLLOW = 0x0001
FREE_MARK = "steamac-pool-free"
LOCK_FILE_NAME = ".pool.lock"
MAIN_BRANCH = "main"
SLOT_PREFIX = "slot-"
GIT_ARGS_CHUNK = 200
# Path-independent caches a new worktree clones from the main checkout (copy-on-write, no data written):
# downloads and toolchains, and the upstream sources that every build resets to its pinned commit
# (`checkout -f` and `clean -fdx`). Build directories, venvs and work/out are not path-independent; the
# disk image is not cloned (one test disk is enough; copy it with `cp -c` when a test boots the VM).
FRESH_CLONES = ("work/cache", "work/build/*/src")

# proc_pidinfo(PROC_PIDVNODEPATHINFO): struct proc_vnodepathinfo, two vnode_info_path (cwd and root),
# each a vnode_info (152 bytes) and a MAXPATHLEN path.
PROC_PIDVNODEPATHINFO = 9
VNODE_INFO_SIZE = 152
MAXPATHLEN = 1024

_libc = ctypes.CDLL("libc.dylib", use_errno=True)
_libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
_libproc.proc_listallpids.argtypes = [ctypes.c_void_p, ctypes.c_int]
_libproc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]


@dataclass(frozen=True)
class Repo:
    """The main checkout: its root, the common git directory and the root of pooled worktrees."""
    main_root: str
    common_dir: str

    @property
    def wt_root(self) -> str:
        """Directory of new worktrees: `<main checkout>-wt`."""
        return self.main_root + "-wt"


@dataclass(frozen=True)
class Worktree:
    """An entry of `git worktree list --porcelain`."""
    path: str
    head: str
    branch: str | None
    locked: bool


def clonefile(src: str, dst: str) -> None:
    """Clones a file or a whole directory with one clonefile(2) call (same APFS volume)."""
    if _libc.clonefile(src.encode(), dst.encode(), CLONE_NOFOLLOW) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), f"{src} -> {dst}")


def git(cwd: str, *args: str) -> str:
    """Runs git and returns stdout; raises on failure."""
    res = subprocess.run(["git", "-C", cwd, *args], capture_output=True)
    if res.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {res.stderr.decode(errors='replace').strip()}")
    return res.stdout.decode("utf-8", "surrogateescape")


def git_ok(cwd: str, *args: str) -> bool:
    """Runs a git check (`rev-parse --verify`, `merge-base --is-ancestor`) and returns whether it passed."""
    return subprocess.run(["git", "-C", cwd, *args], capture_output=True).returncode == 0


def open_main_repo() -> Repo:
    """Returns the main checkout of the current directory. The pool scripts run only from it, so that
    their own shell is never inside a worktree they switch or release."""
    main_root = git(os.getcwd(), "rev-parse", "--show-toplevel").strip()
    common_dir = os.path.abspath(os.path.join(main_root, git(main_root, "rev-parse", "--git-common-dir").strip()))
    if os.path.abspath(os.path.join(main_root, ".git")) != common_dir:
        raise SystemExit("Run from the main checkout, not from a worktree")
    return Repo(main_root, common_dir)


class PoolLock:
    """Exclusive pool lock: creating, taking, releasing and dropping worktrees run one at a time."""

    def __init__(self, repo: Repo) -> None:
        os.makedirs(repo.wt_root, exist_ok=True)
        self._path = os.path.join(repo.wt_root, LOCK_FILE_NAME)
        self._fd = -1

    def __enter__(self) -> PoolLock:
        self._fd = os.open(self._path, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(self._fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"Waiting for worktree pool lock {self._path}", file=sys.stderr)
            fcntl.flock(self._fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc: object) -> None:
        fcntl.flock(self._fd, fcntl.LOCK_UN)
        os.close(self._fd)


def list_worktrees(repo: Repo) -> list[Worktree]:
    """Returns every registered worktree, the main checkout included."""
    result, fields = [], {}
    for line in git(repo.main_root, "worktree", "list", "--porcelain").splitlines() + [""]:
        if line:
            key, _, value = line.partition(" ")
            fields[key] = value
            continue
        if "worktree" in fields:
            branch = fields.get("branch")
            result.append(Worktree(fields["worktree"], fields.get("HEAD", ""),
                                   branch.removeprefix("refs/heads/") if branch else None, "locked" in fields))
        fields = {}
    return result


def admin_dir(wt: str) -> str:
    """The worktree's admin directory in `.git/worktrees` (from its `.git` file)."""
    with open(os.path.join(wt, ".git")) as f:
        line = f.read().strip()
    if not line.startswith("gitdir: "):
        raise RuntimeError(f"{wt}/.git is not a worktree gitdir file")
    return os.path.abspath(os.path.join(wt, line.removeprefix("gitdir: ")))


def is_free(wt: Worktree) -> bool:
    """Whether a worktree is a free pool slot."""
    return os.path.isdir(wt.path) and os.path.isfile(os.path.join(admin_dir(wt.path), FREE_MARK))


def set_free(wt: str, free: bool) -> None:
    """Marks a worktree as a free pool slot or takes the mark off."""
    mark = os.path.join(admin_dir(wt), FREE_MARK)
    if free:
        open(mark, "w").close()
    elif os.path.exists(mark):
        os.remove(mark)


def pool_slots(repo: Repo) -> list[Worktree]:
    """Free pool slots: registered worktrees with the free mark."""
    return [w for w in list_worktrees(repo)[1:] if is_free(w)]


def next_slot_path(repo: Repo) -> str:
    """The first unused `<main checkout>-wt/slot-N`."""
    n = 1
    while os.path.lexists(os.path.join(repo.wt_root, f"{SLOT_PREFIX}{n}")):
        n += 1
    return os.path.join(repo.wt_root, f"{SLOT_PREFIX}{n}")


def clone_caches(repo: Repo, wt: str) -> list[str]:
    """Clones the main checkout's path-independent caches (FRESH_CLONES) into a new worktree."""
    cloned = []
    for pattern in FRESH_CLONES:
        for src in sorted(glob.glob(os.path.join(repo.main_root, pattern))):
            rel = os.path.relpath(src, repo.main_root)
            dst = os.path.join(wt, rel)
            if os.path.lexists(dst):
                continue
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            clonefile(src, dst)
            cloned.append(rel)
    return cloned


def status_entries(cwd: str) -> list[tuple[str, str, str | None]]:
    """Returns (XY, path, rename source) from `git status --porcelain=v1 -z`."""
    parts = git(cwd, "status", "--porcelain=v1", "-z", "-uall").split("\0")
    result, i = [], 0
    while i < len(parts):
        entry = parts[i]
        i += 1
        if not entry:
            continue
        xy, path, orig = entry[:2], entry[3:], None
        if "R" in xy or "C" in xy:
            orig = parts[i]
            i += 1
        result.append((xy, path, orig))
    return result


def remove_path(root: str, rel: str) -> None:
    """Removes a file or directory inside a worktree."""
    full = os.path.join(root, rel)
    if os.path.isdir(full) and not os.path.islink(full):
        subprocess.run(["rm", "-rf", full], check=True)
    elif os.path.lexists(full):
        os.remove(full)


def reset_to_head(wt: str) -> None:
    """Returns tracked files to the branch commit and removes untracked (not ignored) files."""
    tracked, untracked = [], []
    for xy, path, orig in status_entries(wt):
        if xy == "??":
            untracked.append(path)
            continue
        if xy[0] not in " ?":
            git(wt, "reset", "-q", "HEAD", "--", *([orig] if orig else []), path)
        if orig:
            tracked.append(orig)
            untracked.append(path)
        elif xy[0] == "A":
            untracked.append(path)
        else:
            tracked.append(path)
    for i in range(0, len(tracked), GIT_ARGS_CHUNK):
        git(wt, "checkout", "HEAD", "--", *tracked[i:i + GIT_ARGS_CHUNK])
    for path in untracked:
        remove_path(wt, path)


def sync_tree(wt: str, indexed: str) -> int:
    """Moves the index and files of a worktree from commit `indexed` (which they describe) to HEAD:
    unchanged files keep their stat data (and builds stay incremental), only differing files are written.
    Returns how many files differed."""
    target = git(wt, "rev-parse", "HEAD").strip()
    if target == indexed:
        return 0
    git(wt, "reset", "-q", target)
    changed = [p for p in git(wt, "diff", "--name-only", "-z", indexed, target).split("\0") if p]
    present = set(p for p in git(wt, "ls-tree", "-r", "--name-only", "-z", target, "--", *changed)
                  .split("\0") if p) if changed else set()
    for i in range(0, len(changed), GIT_ARGS_CHUNK):
        chunk = [p for p in changed[i:i + GIT_ARGS_CHUNK] if p in present]
        if chunk:
            git(wt, "checkout", "HEAD", "--", *chunk)
    for path in changed:
        if path not in present:
            remove_path(wt, path)
    return len(changed)


def processes_using(root: str) -> list[tuple[int, str]]:
    """Processes whose current directory is inside `root` or whose command line contains `root`
    (a VM booted from the worktree's disk, builds, agent shells). Such a worktree must not be switched.
    Command lines are matched against the path as given and as resolved (/tmp is /private/tmp)."""
    real = os.path.realpath(root)
    forms = {os.path.abspath(root), real, real.removeprefix("/private") if real.startswith("/private/") else real}
    prefixes = {(p.rstrip("/") + "/").casefold() for p in forms}
    folded = (os.path.realpath(root).rstrip("/") + "/").casefold()
    found: dict[int, str] = {}
    res = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True, check=True)
    commands = {}
    for line in res.stdout.splitlines():
        pid_text, _, command = line.strip().partition(" ")
        commands[int(pid_text)] = command
        text = command.casefold()
        if any(p in text + "/" or p.rstrip("/") + " " in text for p in prefixes):
            found[int(pid_text)] = command
    count = _libproc.proc_listallpids(None, 0)
    pids = (ctypes.c_int * (count + 256))()
    count = _libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    info = ctypes.create_string_buffer(2 * (VNODE_INFO_SIZE + MAXPATHLEN))
    for pid in pids[:count]:
        if pid == os.getpid() or pid in found:
            continue
        if _libproc.proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, info, len(info)) != len(info):
            continue
        cwd = info.raw[VNODE_INFO_SIZE:VNODE_INFO_SIZE + MAXPATHLEN].split(b"\0", 1)[0].decode("utf-8", "replace")
        if (cwd.rstrip("/") + "/").casefold().startswith(folded):
            found[pid] = commands.get(pid, f"cwd {cwd}")
    found.pop(os.getpid(), None)
    return sorted(found.items())


def report_busy(path: str) -> bool:
    """Prints the processes using a directory; returns True if there are any."""
    busy = processes_using(path)
    for pid, command in busy[:20]:
        print(f"  pid {pid}: {command[:200]}", file=sys.stderr)
    return bool(busy)
