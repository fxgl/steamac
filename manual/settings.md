# Settings

**English** · [Русский](ru/settings.md) · [简体中文](zh/settings.md) · [日本語](ja/settings.md)

← [Manual](README.md)

## Settings window

**FX Steam Launcher → Settings…** (Cmd+, also works when SteamOS has the keyboard). Choose a
section in the sidebar, or use the settings search and select a result to open the matching section.
Search by game title or Steam App ID separately in **My Games**.

Most changes take effect immediately. If a change needs the next VM start, the shared bar at the
bottom offers **Restart VM to apply**: SteamOS shuts down cleanly and boots again with the new
settings. Settings with special timing or risks still show their warnings. Command-line flags take
precedence for that launch only; the affected control shows, for example, “overridden by command
line (--cpus 6)”.

| Sidebar | Settings |
|---|---|
| **My Games** | Recent games, ratings, engines, game statistics sharing, and [per-game profiles](#per-game-profiles). |
| **For All Games → Display and Graphics** | **Display**, **3D**, and **Shaders**. |
| **For All Games → Controls** | **Mouse** and **Controller**. |
| **For All Games → Sound** | Output device, volume, mute, audio buffer, and whether SteamOS has sound. |
| **System → SteamOS** | Disk image, shared folder, CPU and memory, Steam client, and reset. |
| **System → Network and Streaming** | Network, LAN Remote Play, Moonlight, and SSH. |
| **System → Launcher** | What closing the window does, background behavior, updates, Mac integration, clipboard, and indicators. |
| **Help and Diagnostics** (bottom) | Problem reports, crash reports, the log, and Metal Performance HUD. |

Use the arrows in the sidebar to show or hide the graphics and control pages. A grey GPTK option opens its settings and explains what is missing without changing the engine.

## Display and Graphics

### Display

**Open in full screen** takes effect at the next VM start.

Applies immediately: guest follows window size; **MetalFX super resolution** (off by default): Apple's MetalFX spatial upscaler scales the guest picture to the window's pixel size whenever the window has more pixels than the guest (2× on Retina screens, scaled or fullscreen windows) instead of linear / nearest scaling; it runs on the guest frame in the launcher, so it works for every game and the Steam UI.

At the next VM start: physical size source (auto from display / DPI / mm — `--dpi`, `--display-mm`), refresh rate (`--refresh`), window size (`--display`): standard 16:10, 16:9, 21:9 and 3:2 resolutions from 1280 × 800 (Steam Deck) to 3840 × 2560 (those that do not fit on the display are marked “larger than this screen”; the window is scaled down), “Fit to screen” (largest size for the display, recalculated on every launch), or “Custom…” (W × H fields); **Retina resolution** (optional, off by default): the guest display gets the screen's pixel density (window points × the screen's backing scale, taken at boot; the scale is lowered so no side exceeds 8192 px) at the same EDID physical size, so SteamOS scales its UI up to the same size with sharp text — but games draw 4× the pixels and each frame copy is 4× larger; recommended instead: Retina resolution off + MetalFX super resolution (a 2× upscale on Retina screens).

** Use the area behind the notch in full screen** (off by default) takes effect the next
time you enter full screen. On a MacBook's built-in notched display, the window fills the whole
screen: the notch hides part of the picture, and the picture covers the menu bar while the VM
window has focus. Press Ctrl+Cmd+F to leave full screen. Split View and external displays are
unchanged.

With **Retina resolution** on, a fullscreen guest can use the full native resolution of 5K and
6K displays (for example, 5120 × 2880 on Studio Display or 6016 × 3384 on Pro Display XDR at
their default Retina scaling), rather than being limited to 4094 px on the long side. This can
increase GPU load if you already had Retina resolution enabled.

Gamescope [blocks exactly 4096 × 2160](https://github.com/ValveSoftware/gamescope/blob/a962a4dc136369708657605f87057ba3f9991fda/src/Backends/DRMBackend.cpp#L1008-L1026)
at any refresh rate, so SteamOS Gaming Mode uses the 4095 × 2159 fallback for that size.

**Variable refresh rate.** The VM's display reports VRR support, so SteamOS offers **Enable VRR**
in the Quick Access menu → Performance. With it on, gamescope composites when the game presents a
frame instead of on the virtual refresh, at most at the refresh rate set here: set it to the Mac
display's highest rate (for example 120 Hz) and games at any lower frame rate keep their own frame
timing, with no per-game setting. A 60 FPS game on a 120 Hz virtual display without VRR waits
0–8 ms for the next virtual refresh, so its frames leave the VM 8.3, 16.7 or 25 ms apart. In native
fullscreen on an Adaptive-Sync display macOS also shows each frame when it arrives; a window is
shown at the display's fixed refresh.

#### MetalFX

**Display → Frame generation** is off by default. Change it live for all engines, or choose **Default**, **On** or **Off** in a game’s settings. The choice does not grant DXMT or GPTK access or change Steam compatibility settings.

MetalFX can insert a frame between consecutive frames of the focused game, HDR included (DXMT), on supported GPUs with macOS 26 or later. MoltenVK, KosmicKrisp and GPTK use the SteamOS picture; DXMT uses its own game layer. Generation pauses in Steam, on the desktop, in VR and during Moonlight capture. On a screen of 100 Hz or more the game is held to half the refresh rate (60 fps on 120 Hz), so that every generated frame has a refresh. A slower screen has no such limit: there generation works only while the game itself stays at half the rate or below (30 fps on 60 Hz). It also needs at least 8 fps.

While a game runs, the line under the setting says whether generation works, and why not.

Expect about half a frame of extra input lag and additional GPU load. Without game depth or motion vectors, fast motion and UI may show artifacts. The Metal HUD includes generated frames; game statistics do not.

### 3D

Choose the default 3D engine here. Changes to the default engine take effect at Steam start. 

The [Vulkan driver](vulkan-drivers.md) (`--vulkan-driver`) and permissions for DXMT (`--wmtr-lib`, `--no-wmtr`) and GPTK (`--gptk`, `--no-gptk`) take effect at VM start.

#### GPTK

**Settings → Display and Graphics → 3D → GPTK → Allow GPTK** is experimental and off by default. Enable it only for a trusted VM:
SteamOS can send graphics commands to a process running as your Mac user.

1. Install Rosetta on the Mac and **Proton 11.0 (ARM64)** in SteamOS. Keep a local copy of
   `D3DMetal.framework` from [Apple’s Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/).
   The app includes the adapter, not Apple’s framework.
2. Turn on **Allow GPTK**, select the framework and restart the VM. Use **Choose Framework…** if you move it.
3. Back up local saves: GPTK uses a separate Proton prefix. For D3D11/12, choose **GPTK** in **Settings → My Games**. Use stock Proton for D3D10.

To switch back, choose Vulkan and clear any forced tool in Steam. Turning GPTK off and restarting the VM also makes a saved
selection use stock Proton and its original prefix. The same applies if the framework is missing or
the tool could not be prepared at startup. `--gptk /path/to/D3DMetal.framework` and `--no-gptk`
override the setting for one run.

#### Compatibility

**Settings → Display and Graphics → 3D → Compatibility** tells games about features that Metal has only in part. Some games refuse to start without them, though they run. The switches are on by default, apply to all games and take effect at VM start.

| Switch | What it changes | Limits |
|---|---|---|
| **Report Shader Model 6.6** | DirectX 12 games may use Shader Model 6.6 instead of 6.0 | M2 or newer, KosmicKrisp. A shader that needs a 64-bit atomic operation other than unsigned min or max is left out |
| **Report Feature Level 12_1** | DirectX 12 games see feature level 12_1 instead of 12_0 | KosmicKrisp, macOS 26.4 or later. Conservative rasterization is replaced with the ordinary one |
| **Report a discrete GPU** | Vulkan games do not take the path for integrated GPUs, which can need images Metal does not have (Red Dead Redemption 2) | Both drivers. A game may choose higher graphics settings |

If a game crashes, or objects or effects are missing, turn them off one by one. For one game only, add to its Steam launch options: `VKD3D_SHADER_MODEL=6_0 %command%`, `VKD3D_FEATURE_LEVEL=12_0 %command%` or `STEAMAC_DISCRETE_GPU=0 %command%`. DXMT and GPTK do not use these settings.

### Shaders

KosmicKrisp compilation indicator and progress, cache size and usage. **Clear** removes shaders last used by one game. **Clear Shader Cache…** removes all entries. If the launcher reports a failure, retry after other launchers finish writing.

**Compile shaders ahead of time** compiles the shaders of installed games in the background while no game runs. Turn it off to
save CPU time and battery: games then compile them when they first need them. It applies within half a minute. After you clear
shaders, they are compiled ahead of time again.

**Compile shaders without stopping the game** takes effect at the next VM start.

## Controls

### Mouse

Default mouse capture; per-game overrides in **My Games**.

At the next VM start: **SteamOS cursor size**: Small (24 × 24 px), Medium (48 × 48 px), Default, Large, Extra large. The last three scale with the guest resolution. If Small or Medium is unavailable, SteamOS uses Default.

### Controller

Select a Mac controller under a player in **Mac → SteamOS**. Moving it to an occupied player swaps the two controllers. This lasts until disconnection or VM restart. **Restore automatic assignment** returns to the primary controller and connection order. Moonlight and direct HID slots are reserved. The SteamOS menu in each player card changes how that controller appears until it disconnects. Only a physical DualSense shows the passthrough checkbox. Use player 1 for direct passthrough.

Applies immediately: which physical controller (GameController) drives the virtual pad (first connected or selected), whether SteamOS gets a pad and what it appears as (`--no-gamepad`, `--pad`, see [Controllers](controllers.md#controllers)), whether a DualSense is passed through as itself, whether further controllers are players 2–4, swap A/B and X/Y, stick dead zone, live input test.

## Sound

Applies immediately: output device (System default follows macOS, or a specific CoreAudio device), volume/mute, Low/Normal/Safe buffer — via `krun_snd_control_set_*` (looked up with `dlsym`; builds without these controls disable the fields and explain why).

**SteamOS audio device** (`--no-sound` to disable) takes effect at the next VM start.

## SteamOS

Choose the disk image (`--disk`), create a disk or change the [Steam client](using.md#steam-client)
(`--steam-client`) for the next VM start. Set up a [shared folder](clipboard-and-shared-folder.md#shared-folder)
and optionally use it as a Steam library. Use **CPU and memory** to change the CPU count
(`--cpus`) and VM memory (`--mem`) or see the graphics and macOS memory budgets. **Reset All
Settings…** returns launcher settings to defaults without deleting the disk image.

**VM RAM and graphics share the Mac's memory.** Automatic VM RAM is half of physical RAM
(4–16 GiB). On every boot the launcher also reserves at least 3 GiB, or a quarter of host RAM,
for macOS, other apps and driver overhead; the remainder is the GPU budget (256 MiB–16 GiB,
rounded down to 256 MiB). For a 16 GiB Mac this is 8 GiB VM + 4 GiB GPU + 4 GiB reserve;
a custom 9 GiB VM leaves 3 GiB for graphics. Settings → SteamOS shows both allowances
and warns when custom VM memory leaves less than 2 GiB for graphics or exceeds the total.
Both KosmicKrisp and MoltenVK advertise this budget through Venus's device-local heap and,
when enabled, `VK_EXT_memory_budget`; zink's GL memory queries and DXVK/vkd3d therefore see
the same smaller heap instead of the entire Mac's unified RAM (STEAMAC-S).
`steamac.gpu_mib=` also updates Steam's VRAM-report layer. This guides games' texture budgets,
and a game may go past it. When all programs in SteamOS together hold three quarters of the memory
macOS recommends for graphics (or the budget, if that is larger), further allocations fail with
`VK_ERROR_OUT_OF_DEVICE_MEMORY`: the game that asks gets the error, instead of macOS dropping the
graphics of every program, Steam included. `launcher.log` names the program and its total from
4 GiB on. Lower the texture settings or VM RAM in that case.
For a throwaway-VM check, `--cmdline '… steamac.gpu_mib=3072'` overrides both host and guest
reporting; `host/virglrenderer/test/memory_budget.c` queries heaps/budgets and fills real GPU
buffers up to the advertised heap (run with `VN_DEBUG=mem_budget` to expose the budget extension;
Venus leaves it disabled by default). Never run the allocation test on the developer's disk.

**When SteamOS itself runs out of memory, it closes the game.** If Steam and the screen keep
waiting for memory for about 10 seconds and the compressed swap is at least 90% full, SteamOS ends
the largest game instead of standing still for minutes; Steam keeps running. A game that is short of
memory while SteamOS still responds is left alone. In Desktop Mode without a game it ends the
largest program, but not Steam or Plasma. `launcher.log` then has a line starting with `steamac:
SteamOS stands still for lack of memory`. Give the VM more RAM if a game closes this way.

**RAM that SteamOS frees goes back to macOS.** SteamOS reports the memory it frees (after a game
closes, for example) through free page reporting, and the launcher swaps those 2 MiB blocks for
fresh memory, so the launcher's footprint in Activity Monitor drops instead of staying at its peak
and being compressed or swapped by macOS. `--no-free-page-replace` keeps libkrun's default, which
uses `madvise(MADV_FREE)`, leaving the freed pages charged to the launcher. When a game starts
while macOS is short of memory, a “Your Mac is low on memory” card suggests quitting other apps.

Files a game read stay in SteamOS's page cache after it quits, and that memory is not free, so
free page reporting cannot return it. While macOS reports memory pressure (warning or critical) and
no game runs, the launcher asks SteamOS to drop its clean page cache and compact memory, at most once
every 2 minutes; it also asks 15 s after the last game quits if the Mac is still short of memory then.
SteamOS checks again that no game is running before it drops anything. `--no-memory-reclaim` turns
this off.

While the Mac is short of memory, the launcher pauses background shader pre-compilation for
installed games and limits how many shaders KosmicKrisp compiles at once. Both return to normal
automatically. This also applies with `--no-memory-reclaim`.

After an update of the launcher, shaders of installed games are compiled again in the background,
those of the games played last first. A game started before that is finished has its own compiled
while it loads. Background Vulkan pre-compilation pauses during detected Metal use.
Selecting DXMT or GPTK alone does not affect idle preparation.
The game can still compile its own shaders.

**When the Mac's own disk runs full, SteamOS gets write errors**, and saves or downloads can be lost.
The launcher shows a card when less than 5 GB are left on the disk that holds SteamOS, and again when
less than 1 GB is left, also while SteamOS starts. It counts space macOS can free by itself as free.

**More room for games:** free space on the Mac is not automatically free space inside SteamOS.
The home capacity is fixed when a disk is created. **Settings → SteamOS → Grow Disk…** increases
it without recreating the disk or deleting games (grow only, up to 4096 GiB). If Steam cannot start
because that space has run out, the launcher says so and offers the same dialog. For the running disk,
**Grow and Restart** shuts SteamOS down normally, takes the disk's exclusive lock while the VM is
stopped, enlarges the image, then boots again. SteamOS grows the last home partition with
`systemd-repart`, then its ext4 filesystem with `x-systemd.growfs`, before using it. Other launchers
must be stopped too; suspended VMs still own their disks. APFS / Mac OS Extended consume added space
only as SteamOS writes; exFAT allocates the full added capacity immediately, so growth checks its
free space first. Terminal, with SteamOS stopped:
`work/out/steamac-vm --grow-disk /path/to/steamos.img --home-gib 128`.

**Less capacity (Shrink Disk):** **Settings → SteamOS → Shrink Disk…** lowers home capacity when
used data still fits (the 1 GiB margin is only a pre-check; `resize2fs` has the last word). With
SteamOS stopped, or after it has shut down for **Shrink and Restart**, a one-shot boot with
`steamac.shrink-home=N` + `steamac.slot=stop` runs `e2fsck` and `resize2fs` from the rootfs on
unmounted home, then powers off. The launcher then rewrites the partition table and truncates the
image. If the filesystem is clean and already fits, the launcher finishes without the one-shot
boot. While that boot is running, the launcher refuses quit, restart and updates. The recovery
journal uses sectors 40–108, so the first partition must start at sector 109 or later.
After an interruption `e2fsck` can try to repair and resume the shrink; that is not guaranteed,
so back up the image first. If the shrink fails and home is safe to mount, SteamOS starts with
the original partition table. If home still needs repair, the launcher keeps the journal and
does not start SteamOS. Terminal (clean filesystem already fits, VM stopped):
`work/out/steamac-vm --shrink-disk /path/to/steamos.img --home-gib 192`.

**Reclaim space on the Mac:** after uninstalling games (or after a large Grow), the sparse
`steamos.img` can stay large on disk even though SteamOS no longer needs those blocks.
**Settings → SteamOS → Reclaim Disk Space…** (SteamOS running) asks the guest to `fstrim`
`/home` (and `/var` when mounted); virtio-blk DISCARD punches holes in the Mac image. Capacity
is unchanged — allocated size can drop **only when the image is on APFS**. HFS+ and exFAT cannot
reclaim space this way; the launcher checks the volume before starting. APFS clones and snapshots
may retain the freed blocks, so the Mac's free space need not increase by the same amount.
Shrink Disk changes capacity; Reclaim only punches holes.

For tests: `STEAMAC_DEFAULTS_DOMAIN=<domain>` substitutes the settings domain; `--selftest-settings
--selftest-out DIR` opens the window without a VM and writes a PNG of each settings page; `--control-fifo` has
`settings TAB`, `settings-dump PNG`, `set KEY VALUE` (as from the window), `restart`.

## Network and Streaming

**Network** (`--no-net` to disable) controls SteamOS networking, including SSH, and takes effect at
VM start. **LAN Remote Play** takes effect at VM start; **Enable Moonlight streaming** takes effect
immediately in a running windowed VM. See [Streaming](streaming.md) for pairing, LAN access, ports
and security precautions.

Switch on **Enable SSH** to show the port and login details. The switch and port apply at the next VM start (`--ssh-port`, `--no-ssh`). The
section shows the login, generated password and connection command for the next-start disk when
available. The password can be revealed, copied or regenerated; a new password applies at the
next VM start. With SSH off, the Mac port is closed and the SSH server in SteamOS is disabled.

## Launcher

**When closing the window** chooses between shutting down SteamOS and [suspending it](suspend-and-sleep.md).
In the background, **Mute sound** (on by default) fades audio out briefly and restores it when you
return. **Pause the game** (off by default) freezes only the focused game; Steam, downloads and
updates continue. Online games may disconnect. Click the paused window to resume the game;
the click is not passed to SteamOS.

This section also contains the boot and shutdown overlay, the GPU-idle indicator, the
[startup update check](privacy-and-updates.md#update-check), [clipboard sharing](clipboard-and-shared-folder.md#clipboard),
and Mac integration. Keyboard layouts in [Desktop Mode](desktop-mode.md#desktop-mode) sync immediately;
the Mac's time zone and clock format are picked up at the next VM start.

## Help and Diagnostics

Use **Report a Problem…** to [send a problem report](report-a-problem.md), even with
[crash reports](privacy-and-updates.md#crash-reports-sentry) off. This section also shows the log
path. **Log frame-pacing statistics** (`--perf-stats`) records guest display timing, not game FPS,
without the HUD.

**Metal Performance HUD** (also Ctrl+Cmd+P or **View → Show Metal Performance HUD**) shows FPS,
frame intervals, GPU time and memory at the top right of the VM window. It shows the Mac's drawable
size, which can differ from the game's rendering resolution. Enabling it requires confirmation and
starts at the next VM boot. Turning it off hides it immediately; restart to unload the library.
Apple's HUD has crashed the VM with MoltenVK and KosmicKrisp, even when hidden. If a macOS crash
report shows the HUD on the crashing thread, the launcher disables it for subsequent boots. Crash
reports record the requested and effective HUD state, library injection and driver.

## Per-game profiles

In **Settings → My Games**, search the recent-games table by title or Steam App ID. The most recently played games appear first. Click a game title to open its card. The table also lets you choose the engine and rate the game. The card brings together the
latest session's FPS and 1% low when recorded, other session details, the engine and recommendation,
ratings and sharing, mouse capture (Default/Auto/Off), and shader cache usage. Under **Advanced**,
find **Launch options**. Resetting the profile forgets the saved name and options,
not sessions, rating, sharing or shaders. Clear the game's shaders separately.

Drag the icon beside the game title between apps in the Dock, or to the desktop or a Finder folder.
Click the shortcut in the Dock or double-click it in Finder. FX Steam Launcher starts or resumes SteamOS if needed and asks Steam
to launch the game with its current settings. If Steam has no cached artwork, the icon shows initials.

**Launch options** are space-separated
`NAME=value` words placed before `%command%`, not arbitrary shell commands. The whole string is
limited to 256 characters. Names use the prefixes `VKD3D_`, `DXVK_`, `PROTON_`, `WINE_`, `MESA_`,
`RADV_`, `VK_`, `DXMT_`, `MTL_`, `STEAMAC_`, followed by zero or more `[A-Z0-9_]` characters;
values match `[A-Za-z0-9_.,:;+-]*` (empty is allowed). Assignments are sorted by name; the last
duplicate name wins. Invalid input stays visible with an error and is not saved or sent. An empty field
means the profile adds no overrides.

Expand **Statistics sharing** under **My Games** to find **Share game statistics**. It is off until you agree; see [Game statistics](privacy-and-updates.md#game-statistics). At launch the launcher requests a recommendation only if **Share game statistics** and the game’s **Share** switch are both on. It sends the Steam App ID and the same Mac hardware limits as a manual lookup.
With **Auto**, the table shows the selected engine. Hover over the stars to read the ratings; click the selected star again to clear your rating. Automatic graphics changes are saved after the game exits, not applied to the running game.

**My FPS** shows the game’s average FPS per engine across saved sessions with measurements, excluding generated frames. It works with sharing off. A dash means no measurements.

Player statistics in a game’s details compare Macs with your exact chip to all Macs, including yours if reported. FPS and 1% low are means across sessions with measurements, not averages of configuration medians. Launch success is the share of sessions that opened a game window. Ratings use a four-star scale; the count in parentheses is the number of votes.

Choose a metric to compare engines for your chip and all Macs. A dash means no data. With **Auto** checked, the radio button marks the engine available on this boot. Select a row to choose an engine manually.

Opening **Settings → My Games** does not fetch recommendations. Clicking **Get Recommendation** or
**Retry** sends the game's Steam App ID and this Mac's RAM, GPU core count and performance core
count to the statistics service. If sharing is off for this game or all games, the launcher asks for confirmation first. The service
uses those **My Mac** limits to find profiles from Macs no more powerful than this one and ranks
them by `(runs well + 0.5 × playable with issues) / all ratings`, then higher launch success and fewer
early exits; at least two distinct installs are required (details in [Game statistics](privacy-and-updates.md#game-statistics)).
When a recommendation includes launch options, **Review launch options** opens **Advanced** to show them without applying them. You can refresh an existing recommendation.

**Auto** uses the saved recommended engine and Vulkan driver unless overridden, falling back to Vulkan without a recommendation. **Apply** next to the engine only changes graphics. To replace launch options, click **Apply** next to the options under **Advanced**.

Use the gear beside the engine in the game card or open **Settings → Display and Graphics → 3D** to configure it. DXMT and GPTK require explicit VM-wide permission and a VM restart. Steam compatibility overrides win. At launch a card shows the engine reported by the running tool, including the driver for Vulkan.
The Vulkan driver is selected **per VM boot**, not per process. When a game starts or gains focus
with another profile driver, the launcher offers to restart the VM with that driver and relaunch
the game once Steam is ready. This one-shot override does not change the global driver setting.

Profiles travel over the bidirectional `fx.progress` port (one line per message). Host → guest:
`profiles <base64 of UTF-8 JSON>` replaces the full set on the first agent heartbeat/ready of a boot
and after changes; `launch <appid>` starts `steam steam://rungameid/<appid>` as the session user;
`restart-steam` restarts `steam.service` only after the user agrees. The profile payload is
`{"v":1,"games":{"570":{"gfx":"dxmt","env":"PROTON_LOG=1"}}}`; default/empty fields are omitted,
and `driver` stays host-side. The guest atomically persists it in
`~/.config/steamac/game-profiles.json`. Before graphics/title preparation, the `steam-profiles-wait`
ExecStartPre waits up to 5 s for this boot's synchronization, then snapshots the latest available
set (using the persisted file on timeout). Guest → host: `profiles-ok <sha256 of JSON> applied|pending`;
`pending` means Steam is running with a different applied set and the launcher offers **Restart Steam**
or **Later**. `game-gfx <appid> dxmt|vulkan|gptk` follows `game-proton`. The agent identifies
GPTK by the running game's D3DMetal prefix and DXMT by Proton's `.steamac-dxmt` marker.
Enabling a backend in Settings alone does not count as using it.
Unknown verbs remain ignored so old/new host/guest combinations work.

On Steam start, `steam-title-defaults` puts the profile's launch words in front of the game's launch options:
a later user edit in Steam wins; replacing or removing steamac-owned words does not accumulate
old assignments, and removal restores the previous launch options.

A few games come with default launch options, for example
[DOOM Eternal](vulkan-drivers.md). They apply only if you have set none in Steam. To turn them off, clear
the game's launch options in Steam.

### Mac compatibility badge

A game's page in **Settings → My Games** shows a badge next to its name: **Runs well** (green),
**Known issues** (yellow), **Unplayable / won't start** (red) or **Not rated yet** (outlined).
Hovering it says which ratings it comes from. It uses only ratings, from two sources:

- **Your rating on this Mac**, stored in `game-stats.json`: the badge works offline and with
  **Share game statistics** off.
- **Ratings from Macs like yours or smaller**, which come with the game's recommendation (see above):
  the same answer has its rating counts within the **My Mac** limits. Nothing is fetched for the badge
  on its own, and the counts are forgotten when the launcher quits.

The rule (`MacCompatibility.swift`, checked by `--selftest-settings`):

1. Your own rating decides, whatever others report.
2. Without one, any community rating (the service keeps one per installation and game): the verdict
   the [statistics page](https://fxgl.github.io/steamac/games.html) shows with the same **My Mac**
   limits. That is the rating most players gave; a tie goes to the earlier of *runs well*, *playable
   with issues*, *unplayable*, *does not start*.
3. Otherwise: **Not rated yet**. Sessions alone never colour the badge: a window appearing does not
   show that a game plays, and a run without one can be a quit before it appeared.

*Unplayable* and *does not start* are both red.

The badge never changes a profile or any setting and appears only in the launcher; SteamOS and
Steam's own interface are unchanged.
