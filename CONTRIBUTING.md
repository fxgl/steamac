# Contributing

Thanks for helping. Most contributions need no code: a problem report with logs, a game report or a
translation helps as much as a patch. This file is how everyone works on the project; if something in it
is wrong or missing, change it like any other file.

- [Report a problem](#report-a-problem)
- [Report how a game runs](#report-how-a-game-runs)
- [Translate](#translate)
- [Build and run](#build-and-run)
- [Test](#test)
- [Where things live](#where-things-live)
- [Pull requests](#pull-requests)
- [Commit messages](#commit-messages)
- [License](#license)

## Report a problem

The fastest route is **Help → Report a Problem…** in the launcher (also in the app menu, in
Settings → General, and the **Report…** link or button on the “SteamOS is not responding…” card and in
the window after an unexpected exit). It attaches the launcher and SteamOS logs, with personal data
redacted, goes straight to the developers and shows a short **Report ID**. What it contains is described
in [Report a Problem](manual/report-a-problem.md).

Open a [GitHub issue](https://github.com/fxgl/steamac/issues/new/choose) when you want to follow the
problem in public or add details. Search the existing issues first, and keep one problem per issue. The
issue forms ask for:

- the Report ID, if you sent a report;
- the launcher version and your Mac (chip, RAM, macOS version);
- the Vulkan driver (KosmicKrisp or MoltenVK) and, for games, the graphics path (Vulkan, DXMT or GPTK);
- what you did, what you expected and what happened;
- the game's name and Steam App ID, if a game is involved.

When a Windows game fails, set its Steam launch options to `PROTON_LOG=1 %command%`, reproduce the
problem once and send a new report: without Proton logs the game's own error is not visible.

## Report how a game runs

Turn on **Share game statistics** in **Settings → Games** and rate the games you play (Runs well,
Playable with issues, Starts, but unplayable, Does not start). The aggregated results appear on the
[statistics page](https://fxgl.github.io/steamac/games.html) and feed the recommended per-game profiles.
What is collected is listed in
[Crash reports, updates and game statistics](manual/privacy-and-updates.md#game-statistics).

When a game does not start or misbehaves in a way a rating cannot describe, open a **Game compatibility**
issue with its App ID and a Report ID.

## Translate

| What | Languages | Files |
|---|---|---|
| Launcher | English (source), Russian, Simplified Chinese | `host/launcher/Localizable.xcstrings`, `host/launcher/InfoPlist.xcstrings` |
| README and manual | English, Russian, Simplified Chinese | `README.md`, `README.ru.md`, `README.zh.md`; `manual/`, `manual/ru/`, `manual/zh/` |
| Website | English, Russian, Simplified Chinese, Spanish (`en`, `ru`, `zh`, `es`) | `docs/` |

The Japanese (`ja`) README (`README.ja.md`) and manual (`manual/ja/`) are maintained by the community on
a best-effort basis.

**Launcher.** Keys are the English text. SwiftUI literals (`Text("…")`, `Button("…")`) are localized
automatically; every other UI string is `String(localized: "… \(value) …")`, one sentence per key with
the arguments interpolated, never assembled from fragments. Text for logs and the command line stays a
plain English string. `host/launcher/build.sh` extracts the strings, adds new keys to
`Localizable.xcstrings`, marks removed ones stale and prints what is untranslated; commit the catalog
together with the code that changed it. Russian (`ru`) and Simplified Chinese (`zh-Hans`) must be
complete: `host/launcher/dist.sh` refuses a release otherwise.

```sh
python3 host/launcher/l10n.py check --strict       # every key translated, same format arguments, no stale keys
python3 host/launcher/l10n.py export ru todo.json  # the keys ru lacks, with their comments, for a translator
python3 host/launcher/l10n.py import ru done.json  # {"key": "text"} or {"key": {"plural": {"one": …, "other": …}}}
```

After an import, run `host/launcher/build.sh` once: its sync rewrites the catalog in xcstringstool's
formatting. Xcode can also open the catalogs directly. To see a language without changing the system's:
`work/out/steamac-vm -AppleLanguages '(ru)' …`. More in [Languages](manual/using.md#languages).

**README and manual.** Every language keeps the same files and sections. The README stays short;
details go to the matching `manual/` page.

**Website.** Include a `<span lang>` for each language in every translated label and in every news
item, and keep dynamic JavaScript labels in all four languages too.

If you change text outside the website in one language and cannot translate it, say so in the pull
request.

## Build and run

You need a Mac with Apple silicon, macOS 15 or later, ~150 GB free, Xcode 26+ (the full installation),
Homebrew, rustup and OrbStack (or Docker with arm64 and privileged containers). Homebrew packages:
`meson ninja pkg-config dtc xz lld sshpass go`. KosmicKrisp is built only on macOS 26 or later.

```sh
./build.sh          # everything: host stack, guest kernel, Mesa, disk image
./build.sh host     # macOS: Vulkan drivers, libepoxy, virglrenderer, D3DMetal adapter, libkrun, launcher
./build.sh guest    # guest: kernel, rootfs, Mesa, Neptune, initramfs, layer, disk
./build.sh dxmt     # DXMT host executor and guest payload (needs Rosetta and linux/amd64 Docker)
./run.sh            # SteamOS in a window; extra arguments go to work/out/steamac-vm
```

Everything is built into `work/`, which git ignores. Each step is idempotent and can be re-run on its
own. Details, including how to rebuild single guest artifacts, are in
[Building from source](manual/building.md).
The standard build includes the open-source GPTK integration. Apple's `D3DMetal.framework` and
Rosetta are only needed to [run games with GPTK](manual/settings.md#gptk), not to build the app.

### Working on the launcher

After one `./build.sh host`, `host/launcher/build.sh` rebuilds only the launcher. Things to know:

- It takes libkrun's headers and dylib from `$KRUN_PREFIX` (default `work/out/host`) and stops with
  `missing …/include/libkrun.h (build host/libkrun first or set KRUN_PREFIX)` when they are not there.
- It reads MoltenVK's patch revision from `$KRUN_PREFIX/MOLTENVK.txt`, written by
  `host/moltenvk/build.sh` (and KosmicKrisp's from `KOSMICKRISP.txt` when
  `libvulkan_kosmickrisp.dylib` is there). If that file is missing, the script exits with status 1
  and **no message**: the `sed … | head -1` pipeline discards stderr and fails under
  `set -euo pipefail`. If the build stops right after the libkrun checks, run `host/moltenvk/build.sh`
  (or `./build.sh host`), or point `KRUN_PREFIX` at a tree that has the file.
- It installs `work/out/steamac-vm`, then assembles `work/out/FX Steam Launcher.app`, unless
  `STEAMAC_NO_BUNDLE=1` is set or the guest images (`Image`, `initramfs.cpio.gz`,
  `steamac-layer.img`) are not built yet. `bundle.sh` refuses guest artifacts whose `.inputs.json`
  build receipts are missing or stale and names the step to rerun.
- It syncs and checks the localizations (see [Translate](#translate)).

The dev binary `work/out/steamac-vm` sends crash reports tagged `environment=development`; pass
`--no-crash-reports` (or set `STEAMAC_SENTRY=0`) when you do not want them. It uploads no game
statistics unless `STEAMAC_GAME_STATS_URL` is set and does not check for updates at startup. All options:
`work/out/steamac-vm --help`.

### Several worktrees

`work/` of one checkout holds hours of builds and tens of GB, and it holds absolute paths (meson and cargo
build directories, venvs, `prefix=` in `work/out/host/lib/pkgconfig`): a copied or moved tree builds from,
and installs into, the old one. Worktrees for parallel tasks therefore come from a pool and go back to it,
always from the main checkout:

```sh
python3 -B scripts/worktree/clone_worktree.py <branch> [--base <revision>]   # prints the worktree path
python3 -B scripts/worktree/release_worktree.py <path or branch> [--discard]  # when the task is done
python3 -B scripts/worktree/release_worktree.py --list                         # free slots
```

`clone_worktree.py` takes the free worktree whose commit is closest to the branch and switches it in
place, rewriting only the files that differ, so its `work/` builds stay incremental. With an empty pool it
checks out `<main checkout>-wt/slot-N` and clones `work/cache` and the upstream sources `work/build/*/src`
from the main checkout copy-on-write. `release_worktree.py` refuses a worktree with uncommitted changes or
one a process still uses (a VM booted from its disk, a build, a shell inside it), detaches HEAD, deletes the
branch if `main` contains it and marks the worktree free; nothing is moved or deleted. Do not
`git worktree remove`, `rm -rf` or move a worktree; `--drop <slot|all>` deletes free slots when disk space
is needed. A new worktree has no `work/out/steamos.img`; a test that boots the VM clones one with
`cp -c <main checkout>/work/out/steamos.img work/out/`, and the clone stays with the worktree.

## Test

There is no CI: the pull request says what you ran. Pick what covers your change.

**Launcher self-tests.** They run without booting a VM:

| Command (`work/out/steamac-vm …`) | What it checks |
|---|---|
| `--selftest-settings [--selftest-out DIR]` | The Settings window (a PNG of every tab) and settings validation |
| `--selftest-provision [--reference-disk IMG]` | The disk creator: GPT against `work/out/steamos.img` (read-only), squashfs and CMS against the `work/cache/rootfs` cache, cpio, SHA-512 crypt, network and filesystem errors |
| `--selftest-overlay [--selftest-out DIR]` | The boot/shutdown overlay with synthetic progress |
| `--selftest-pill [--selftest-out DIR]` | Boot overlay vs progress pill, and the no-picture guard |
| `--selftest-stall [--selftest-out DIR]` | The GPU-idle and “not responding” indicator |
| `--selftest-display [--headless] [--selftest-out DIR]` | Synthetic frames through the display backend |
| `--selftest-pointer` | Host pointer to guest cursor mapping (Retina, letterbox, MetalFX) |
| `--selftest-game-layers` | Game layer visibility and the Metal HUD policy |
| `--selftest-metal-cache` | Recovery from an inaccessible Metal module cache |
| `--selftest-remote-play` | Steam Remote Play packet parsing and address rewriting |
| `--selftest-stream` | Moonlight streaming protocol and media checks |

With a booted VM: `--input-selftest S` (synthetic key, mouse and gamepad input), `--resize-selftest S`
(with `--frame-dump`), and `--control-fifo PATH` for scripted input and the Settings, Report a Problem
and statistics commands described in the manual pages.

For any launcher change, run a clean `host/launcher/build.sh` (no new untranslated keys),
`--selftest-settings` and `--selftest-provision`, plus the self-tests of the area you touched.

**Guest scripts.** `scripts/test/` holds host-side checks that run the real guest scripts against
fixtures, named after the script they cover, for example
`python3 scripts/test/steam-native-resolution.py` for `guest/layer/usr/lib/steamac/steam-native-resolution`
or `bash scripts/test/steam-gfx-path.sh`. `scripts/test/shrink-home.py` covers `guest/initramfs/init`,
`scripts/test/hid-passthrough.py` the launcher's HID routing. Some tests (`vkd3d-tiled.sh`,
`provision-test-disk.sh`) need Docker or a throwaway VM; the header of each script says how to run it.

**Graphics stack.** Patch series keep their tests next to them (`host/libkrun/test/`,
`host/kosmickrisp/test/`, `host/moltenvk/repro/`). For failures that span the guest and host,
see [how to run and contribute regression tests](tests/README.md).
Say which games you ran, on which Mac and driver.

**Website.** Serve `docs/` locally (`python3 -m http.server -d docs 8000`) and check the page in all four
languages. **Statistics service:** `cd services/game-stats && npm install && npm test`.

## Where things live

| Directory | What it is |
|---|---|
| `host/launcher/` | The macOS app (Swift/AppKit): window, input, sound, settings, updates |
| `host/libkrun/` | The VMM, with patches in `patches/` |
| `host/virglrenderer/` | Venus on the host, with patches |
| `host/moltenvk/`, `host/kosmickrisp/` | The two Vulkan-on-Metal drivers, with patches |
| `host/dxmt/`, `wmtr/` | Direct3D 11 straight to Metal (experimental) |
| `guest/` | Guest kernel, Mesa, initramfs and the read-only layer over SteamOS |
| `scripts/` | Disk image build and test scripts (`scripts/test/`) |
| `tests/` | Cross-component regression tests and [contributor guide](tests/README.md) |
| `services/game-stats/` | The public game statistics API |
| `docs/` | The website (GitHub Pages) |
| `manual/` | The user and developer manual |

Each component, its pinned upstream and what its patches do are described in
[How it works](manual/architecture.md).

## Pull requests

1. Fork the repository and branch from the current `main`:

   ```sh
   git remote add upstream https://github.com/fxgl/steamac.git
   git fetch upstream
   git switch -c short-topic upstream/main
   ```

2. Keep one topic per pull request and one logical change per commit. A fix, a refactor and a
   translation pass are separate commits; unrelated changes are separate pull requests.
3. Keep the branch on top of `main` by rebasing (`git rebase upstream/main`, then
   `git push --force-with-lease`), not by merging `main` into it.
4. Open the pull request against `main` and fill in the template: what and why, the issues and Sentry
   ids it addresses, screenshots for visible changes, translations and docs.
5. Say how you tested it: the Mac, the macOS version, the Vulkan driver, and the games or scripts you
   ran.
6. For a larger change (a new feature, a new patch series, a different default), open an issue first so
   the approach is agreed before the work.

**No exceptions for single games or engines in the code.** A fix must not know which program it serves: no
checks of a game's name, Steam App ID, executable, `applicationName` or `pEngineName`, and no feature
reported as supported only for one title. A game shows the
problem; the fix goes where the cause is and helps every program that does the same:

- find what the game does that we handle wrongly (an API call, a shader construct, a limit, a timing), and
  decide by that, not by the name;
- implement a missing feature or emulate it correctly. If Metal cannot do it, say so in the issue: a
  feature that is reported but not implemented breaks other programs silently. Where games refuse to start
  over the missing part though they run without it, it can become a switch in the settings for all games,
  with its limits written next to it ([Compatibility](manual/settings.md#compatibility));
- add a test that reproduces the cause without the game.

Naming the game in a commit message, a comment or a test is fine: that is the evidence. Settings a user
chooses for a game (launch options, per-game profiles) are the user's, not exceptions. A pull request that
needs an exception in the code is not merged; describe the cause in an issue instead, and we will look for
the general fix together.

**Default launch options for a game** go into one file,
`guest/layer/usr/lib/steamac/launch-options.json`, and nowhere else. An entry has only what a user could type
into Steam's launch options: `env` (`NAME=value` words) and `command` (what follows them, with `%command%`).
`reason` says what goes wrong without it, `tested` where it was tried: the Mac, the driver, and how far the
game got. Use it when the game needs to be started differently, or while there is no general fix. When there
is one, remove the entry in the same pull request. `python3 scripts/test/steam-title-defaults.py` checks the
file.

If the change affects what users see or do, update the English, Russian and Simplified Chinese README
and manual in the same pull request, or say which translations are still needed.

Patches to upstream projects go into that component's `patches/` series as numbered files, using the
next free number (`host/libkrun/patches/NNNN-short-description.patch`). Mention the number in the commit
subject.

**How a pull request lands.** The maintainer reviews it, rebases your commits onto `main` (you stay the
author, the pull request number is added to the subject) and often adds a follow-up commit
`<area> review fixes (#N): …`. GitHub then shows the pull request as **Closed**, not **Merged**, and the
commits in `main` have different hashes from your branch; the maintainer's comment names the commit. That is
the normal flow, not a rejection. Start your next change from a fresh `upstream/main`.

## Commit messages

```
<area>: <what the change does, in the imperative> (<references>)

<Why: the symptom, its cause, and what the change does about it.>

<How it was verified.>
```

- **Area**: the component, as in `git log`: `launcher`, `guest`, `HID`, `libkrun`, `virglrenderer`,
  `MoltenVK`, `KosmicKrisp`, `SPIRV-Cross`, `DXMT`, `game-stats`, `Site`, `README`, `docs`. A commit that
  adds to a patch series names the patch numbers:
  `KosmicKrisp 0105 (STEAMAC-DN/DP): zero counters for query pools of unsupported types`.
- **References** at the end of the subject: Sentry issue ids (`STEAMAC-CV`) and GitHub issues (`#101`).
- **Body**: why, not only what. Name the evidence (the crash, the log line, the measurement) and the
  cause, then what changed.
- **Verification**: what you built and ran, for example `launcher build; --selftest-settings and
  --selftest-provision pass`. If something cannot be tested, say why. Mention translations
  (`New strings translated (ru, zh-Hans)`) and docs (`README en/ru/zh`).

An example from the history:

```
launcher: unregister HID callbacks when a passthrough device is released (STEAMAC-CV)

STEAMAC-CV (1.9.15, M4, Joy-Con L/R): SIGSEGV at HIDPassthrough.swift:474 loading the weak owner of an
unretained Device callback context, registers holding ASCII/date bytes (freed memory). Device.deinit
unscheduled and closed the IOHIDDevice but never unregistered its input-report and removal callbacks.
[…]

deinit now unregisters both callbacks with the original context before unscheduling, closing and
freeing the report buffer. Verified: launcher build, --selftest-settings and --selftest-provision pass.
No regression test: delivering reports needs a virtual HID device (IOHIDUserDevice entitlement).
```

## License

By contributing you agree that your contribution is licensed under the license applicable to the part
of the project it changes: Apache-2.0 by default; GPL-2.0-only for Linux kernel patches and
configuration (`guest/kernel/patches/`, `guest/kernel/config/`, `guest/kernel/config-steamac`);
MIT for Mesa and virglrenderer patches (`guest/mesa/`, `host/virglrenderer/patches/`) and the
Valve-derived gamescope session files; LGPL-2.1-or-later (LGPL-2.1+) for DXMT patches (`host/dxmt/patches/`);
and BSD-3-Clause for the DXMT remoting layer (`wmtr/`). See [NOTICE](NOTICE) and [LICENSES/](LICENSES/).

If you add third-party files (vendored code, fonts, images), add them to `NOTICE` with their license and
put the license text in `LICENSES/` if it is not there yet.
