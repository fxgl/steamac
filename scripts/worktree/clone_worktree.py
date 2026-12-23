#!/usr/bin/env python3
"""Gets a git worktree for a task: a free one from the pool, or a new one.

A new worktree starts without builds: `work/` takes hours of Mesa, libkrun and guest builds and grows to
tens of GB, and every abandoned worktree kept its own copy. Released worktrees (release_worktree.py) stay
in place with their `work/`, so a task first takes a free one:

1. the free slot whose commit has the fewest differing files to the target is chosen (slots in use by a
   process are skipped);
2. HEAD is set to the task branch (existing, or new from the base), the index moves to its commit and only
   the differing files are written: unchanged files keep their mtime, builds stay incremental;
3. leftovers of the previous task (uncommitted edits, untracked files; not ignored ones such as `work/`)
   are reset to the branch commit.

The worktree keeps its path (`<main checkout>-wt/slot-N`): `work/` holds absolute paths, see
worktree_lib.py. If the pool is empty (or --fresh or --path is given), a new worktree is checked out at
`<main checkout>-wt/slot-N` (or --path), and the main checkout's path-independent caches (`work/cache`,
upstream sources `work/build/*/src`) are cloned into it copy-on-write, so its first build fetches nothing.

Usage:
  clone_worktree.py <branch> [--base <revision>] [--path <dir>] [--fresh]
The base of a new branch defaults to `main`. Runs are serialized by the pool lock.
"""
from __future__ import annotations

import argparse
import os
import sys

from worktree_lib import (MAIN_BRANCH, PoolLock, Repo, Worktree, clone_caches, git, git_ok, list_worktrees,
                          next_slot_path, open_main_repo, pool_slots, processes_using, reset_to_head, set_free,
                          status_entries, sync_tree)


def resolve_target(repo: Repo, branch: str, base: str | None) -> tuple[str, bool]:
    """Returns the commit the worktree ends up on, and whether the branch already exists."""
    if git_ok(repo.main_root, "rev-parse", "--verify", "-q", f"refs/heads/{branch}"):
        return git(repo.main_root, "rev-parse", f"refs/heads/{branch}").strip(), True
    return git(repo.main_root, "rev-parse", "--verify", f"{base or MAIN_BRANCH}^{{commit}}").strip(), False


def changed_count(repo: Repo, old: str, new: str) -> int:
    """How many files differ between two commits (a tree comparison, no disk walk)."""
    return sum(1 for p in git(repo.main_root, "diff", "--name-only", "-z", old, new).split("\0") if p)


def acquire_from_pool(repo: Repo, slot: Worktree, branch: str, target: str, branch_exists: bool) -> int:
    """Switches a free slot to the task branch in place."""
    set_free(slot.path, False)
    if not branch_exists:
        git(repo.main_root, "branch", branch, target)
    git(slot.path, "symbolic-ref", "HEAD", f"refs/heads/{branch}")
    return sync_tree(slot.path, slot.head)


def create_fresh(repo: Repo, wt: str, branch: str, target: str, branch_exists: bool) -> list[str]:
    """Checks out a new worktree and clones the path-independent caches into it."""
    if branch_exists:
        git(repo.main_root, "worktree", "add", "-q", wt, branch)
    else:
        git(repo.main_root, "worktree", "add", "-q", "-b", branch, wt, target)
    return clone_caches(repo, wt)


def main() -> int:
    """Hands out a worktree for a task."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("branch")
    parser.add_argument("--base", help=f"base of a new branch (default {MAIN_BRANCH})")
    parser.add_argument("--path", help="create a new worktree at this path")
    parser.add_argument("--fresh", action="store_true", help="create a new worktree even if the pool has free slots")
    args = parser.parse_args()

    repo = open_main_repo()
    with PoolLock(repo):
        target, branch_exists = resolve_target(repo, args.branch, args.base)
        if branch_exists:
            owner = next((w.path for w in list_worktrees(repo) if w.branch == args.branch), None)
            if owner:
                print(f"Branch {args.branch} is already checked out in {owner}", file=sys.stderr)
                return 2

        slots = [] if args.fresh or args.path else [
            s for s in pool_slots(repo) if not s.locked and not processes_using(s.path)]
        if slots:
            slot = min(slots, key=lambda s: changed_count(repo, s.head, target))
            wt = slot.path
            print(f"Taking pool slot {wt} @ {slot.head[:10]}")
            detail = f"pool, {acquire_from_pool(repo, slot, args.branch, target, branch_exists)} files rewritten"
        else:
            wt = os.path.abspath(args.path) if args.path else next_slot_path(repo)
            if os.path.lexists(wt):
                print(f"Path already exists: {wt}", file=sys.stderr)
                return 2
            cloned = create_fresh(repo, wt, args.branch, target, branch_exists)
            detail = f"new, cloned {', '.join(cloned) or 'no caches'}"
        reset_to_head(wt)

    left = status_entries(wt)
    print(f"Worktree ready ({detail}): {wt} ({args.branch} @ {target[:10]}); status entries: {len(left)}")
    for xy, path, _ in left[:20]:
        print(f"  {xy} {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
