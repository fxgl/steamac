#!/usr/bin/env python3
"""Returns a task's worktree to the pool instead of deleting it.

Deleting a worktree throws away its `work/` (hours of builds) and the next task would build them again.
This keeps the worktree and its builds where they are:

1. checks that no process uses the worktree (current directory inside it, or its path on the command
   line: a VM booted from its disk, builds, agent shells) and that it has no uncommitted changes
   (--discard resets them and removes untracked files; ignored files such as `work/` stay);
2. detaches HEAD at its commit; the task branch is deleted if `main` contains it (otherwise it stays, no
   commits are lost);
3. marks the worktree as a free pool slot. Its path does not change.

The next `clone_worktree.py <branch>` takes the slot and switches it to the new task. Any linked worktree
can be released, also one created by hand before the pool existed.

Usage:
  release_worktree.py <path or branch> [--discard] [--keep-branch]
  release_worktree.py --list
  release_worktree.py --drop <slot path|all>   delete free slots from disk (and their work/)
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys

from worktree_lib import (MAIN_BRANCH, PoolLock, Repo, Worktree, admin_dir, git, git_ok, list_worktrees,
                          open_main_repo, pool_slots, report_busy, reset_to_head, set_free, status_entries)


def find_worktree(repo: Repo, target: str) -> Worktree | None:
    """Finds a linked worktree by path or branch name."""
    path = os.path.realpath(target)
    linked = list_worktrees(repo)[1:]
    return (next((w for w in linked if os.path.realpath(w.path) == path), None)
            or next((w for w in linked if w.branch == target), None))


def release(repo: Repo, target: str, discard: bool, keep_branch: bool) -> int:
    """Returns a task's worktree to the pool."""
    wt = find_worktree(repo, target)
    if wt is None:
        print(f"No linked worktree for {target}", file=sys.stderr)
        return 2
    if wt.locked:
        print(f"Worktree is locked (git worktree lock): {wt.path}", file=sys.stderr)
        return 2
    if os.path.exists(os.path.join(admin_dir(wt.path), "info", "sparse-checkout")):
        # A pool slot must be a full tree, or the next task would get an incomplete worktree.
        print(f"Sparse worktree cannot be pooled, remove it instead: {wt.path}", file=sys.stderr)
        return 2
    if report_busy(wt.path):
        print(f"Worktree is in use, stop these processes first: {wt.path}", file=sys.stderr)
        return 2

    if discard:
        reset_to_head(wt.path)
    dirty = [f"{xy} {path}" for xy, path, _ in status_entries(wt.path)]
    if dirty:
        print(f"Worktree has uncommitted changes, commit them or pass --discard: {wt.path}", file=sys.stderr)
        for line in dirty[:20]:
            print(f"  {line}", file=sys.stderr)
        return 2

    git(wt.path, "update-ref", "--no-deref", "HEAD", wt.head)
    if wt.branch and not keep_branch:
        if git_ok(repo.main_root, "merge-base", "--is-ancestor", wt.head, f"refs/heads/{MAIN_BRANCH}"):
            git(repo.main_root, "update-ref", "-d", f"refs/heads/{wt.branch}", wt.head)
            print(f"Deleted branch {wt.branch} (merged into {MAIN_BRANCH})")
        else:
            print(f"Kept branch {wt.branch}: {wt.head[:10]} is not in {MAIN_BRANCH}")
    set_free(wt.path, True)
    print(f"Released to pool: {wt.path} @ {wt.head[:10]}; free slots: {len(pool_slots(repo))}")
    return 0


def list_pool(repo: Repo) -> int:
    """Prints the free pool slots and how far they are behind main."""
    slots = pool_slots(repo)
    main = git(repo.main_root, "rev-parse", f"refs/heads/{MAIN_BRANCH}").strip()
    for slot in slots:
        behind = git(repo.main_root, "rev-list", "--count", f"{slot.head}..{main}").strip()
        print(f"{slot.path}\t{slot.head[:10]}\t{behind} commits behind {MAIN_BRANCH}"
              + ("\tlocked" if slot.locked else ""))
    print(f"Free slots: {len(slots)}")
    return 0


def drop(repo: Repo, target: str) -> int:
    """Deletes free pool slots from disk and unregisters them from git."""
    slots = pool_slots(repo)
    path = os.path.realpath(target)
    chosen = slots if target == "all" else [s for s in slots if os.path.realpath(s.path) == path]
    if not chosen:
        print(f"No free pool slot {target}", file=sys.stderr)
        return 2
    for slot in chosen:
        if report_busy(slot.path):
            print(f"Pool slot is in use, skipped: {slot.path}", file=sys.stderr)
            continue
        subprocess.run(["rm", "-rf", slot.path], check=True)
        print(f"Dropped {slot.path}")
    git(repo.main_root, "worktree", "prune")
    return 0


def main() -> int:
    """Parses the arguments and runs the pool operation."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("target", nargs="?", help="worktree path or branch to release")
    parser.add_argument("--discard", action="store_true", help="drop uncommitted changes and untracked files")
    parser.add_argument("--keep-branch", action="store_true", help="keep the task branch even if merged")
    parser.add_argument("--list", action="store_true", help="list free pool slots")
    parser.add_argument("--drop", metavar="SLOT", help="delete a free pool slot (or 'all') from disk")
    args = parser.parse_args()

    repo = open_main_repo()
    if args.list:
        return list_pool(repo)
    if not args.drop and not args.target:
        parser.error("worktree path or branch is required")
    with PoolLock(repo):
        if args.drop:
            return drop(repo, args.drop)
        return release(repo, args.target, args.discard, args.keep_branch)


if __name__ == "__main__":
    sys.exit(main())
