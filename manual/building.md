# Building from source

**English** · [Русский](ru/building.md) · [简体中文](zh/building.md) · [日本語](ja/building.md)

← [Manual](README.md)

## Requirements

- Apple Silicon Mac, macOS 15+, ~150 GB of free space (the disk image is sparse).
  The launcher needs Hypervisor.framework on the Mac itself: inside a macOS virtual machine (Paravirtual GPU,
  `kern.hv_vmm_present`) or without `kern.hv_support` it explains that and exits before starting the VM (STEAMAC-15).
- Xcode 26+ (full installation: its `actool` builds the app icon from an Icon Composer document), Homebrew, rustup.
- KosmicKrisp (optional, alternative Vulkan driver): built only on macOS 26+; `host/kosmickrisp/build.sh`
  installs its Homebrew dependencies (`llvm spirv-llvm-translator spirv-tools vulkan-loader glslang`).
- OrbStack (or Docker with arm64 and `--privileged`): the kernel, Mesa, and disk image are built in Linux containers.
- Homebrew packages: `meson ninja pkg-config xz sshpass go` (`go`: license inventory of the bundled gvproxy/desync).
- libepoxy 1.5.10 is built from pinned sources by `host/libepoxy/build.sh`, before virglrenderer and
  libkrun; all three use `MACOSX_DEPLOYMENT_TARGET=15.0`, including on macOS 26/27 build hosts.
  Bundling rejects Mach-O deployment targets above macOS 15.0 (KosmicKrisp alone may require 26.0).

## Building and running

```sh
./build.sh          # Vulkan stack: MoltenVK, virglrenderer, libkrun, launcher, kernel, Mesa, disk
./build.sh dxmt     # DXMT + wmtr host executor and guest payload; then rebuild layer and launcher (below)
./run.sh            # a window with SteamOS
```

Build parts separately: `./build.sh host`, `./build.sh guest`, or the scripts in the table below.
The SteamOS image is downloaded from Valve's servers (a signed RAUC bundle); its signature and
sha256 are verified.

Guest release artifacts have adjacent `.inputs.json` build receipts binding their selected Git
working-tree inputs to their output bytes. Relevant dirty edits invalidate them; unrelated commits
do not. `host/launcher/bundle.sh` refuses missing/stale receipts before modifying the app;
`dist.sh` also validates the receipts and resources inside an existing app before packaging it.
The error names the step to rerun. To refresh the guest artifacts for packaging, run
`./build.sh guest-artifacts` and then `host/launcher/build.sh`. The first command builds the kernel,
initramfs and guest layer, reuses verified Mesa libraries when available, and skips SteamOS disk
assembly. Kernel builds reuse the build volume without `clean`.
For shader precompilation, build the optional replayer with `guest/fossilize/build.sh`
before building the guest artifacts.
`ALLOW_NO_VENUS=1` layers are test-only and cannot be released.
Keep `initramfs.cpio.gz.busybox-version`, `initramfs.cpio.gz.busybox-copyright` and
`steamac-layer.img.rustc-version` with the images. The build receipts cover these license inputs too.

On ARM64 Debian Linux, set `STEAMAC_GUEST_MODE=native` when running
`scripts/build-image.sh` with the image builder's dependencies installed locally.
The layer step also needs a Rust toolchain with the `aarch64-unknown-linux-musl`
target and verified guest Mesa and Neptune outputs. Initramfs and disk work require device
or mount privileges. Native images are for testing only. Rebuild with Docker for release receipts.

VM options: `./run.sh --display 1920x1080 --cpus 10 --mem 24576` (full list:
`work/out/steamac-vm --help`).

Frame pacing: `./run.sh --perf-stats` (or `STEAMAC_PERF_STATS=1`) prints guest-frame and on-screen
frame intervals to the terminal every 5 s (p50/p95/p99/max, number of intervals > 25 and > 50 ms).
The guest's virtual refresh (Settings → Display → Refresh rate) is not phase-locked to the Mac's
display, so a guest frame flushed near a refresh boundary used to appear one refresh early or late:
a 60 Hz guest on a 120 Hz display held frames for one, two or three refreshes (`vsyncs(120 Hz)
1:16 2:275 3:10`). Each frame is now presented with a minimum on-screen time of the whole display
refreshes that fit in one guest frame, less 0.5 ms (`present(_:afterMinimumDuration:)`, recomputed
when the window changes screens): 60 Hz holds every frame for 2 refreshes on 120 Hz and 4 on 240 Hz,
2 or 3 as the ratio requires on 144 Hz, never 1; nothing changes when the guest refresh is more
than half the display's (60 Hz on a 60 or 100 Hz display, 120 Hz on 120 or 144 Hz). It never
exceeds a guest frame, so it cannot slow the guest down, and on an Adaptive-Sync display (which
reports its fastest refresh) a frame is shown when it arrives once that minimum has passed. While
a presented frame still waits, the next one is drawn when it is shown (or after 0.1 s if macOS
never reports it) instead of blocking the main thread in `nextDrawable`. The log says `display
pacing: guest frames stay on screen at least … ms`; `STEAMAC_EVEN_PACING=0` restores presenting
at the next refresh.
For a game that runs at 60 FPS (Noita), a 60 Hz guest refresh on a 120 Hz display gives even
2-refresh frames; a 120 Hz guest on a 120 Hz display cannot be evened out.
Stutters when a new effect first appears come from Metal shader compilation (~50–100 ms per
pipeline); Metal caches the result on disk, so the effect does not stutter again, even after
restarting the game or VM (measured via Venus: 102 ms → 0.95 ms per pipeline in a new process).

Steam Shader Pre-Caching and “Allow background processing of Vulkan shaders” (Settings → Downloads)
are on by default in the VM. Pre-caching is what brings Proton the transcoded cutscene videos: Steam
downloads them per game (`steamapps/shadercache/<appid>/transcoded_video.foz`, e.g. 836 MB for
Heroes of Might and Magic: Olden Era, 3.8 GB for Diplomacy is Not an Option) and passes
`STEAM_COMPAT_TRANSCODED_MEDIA_PATH` to Proton, which plays them for videos it cannot decode itself;
with pre-caching off those videos show a placeholder. DXVK's own cache (DXVK 2.7) lives in the game's
Wine prefix and works either way. The cost: every pipeline Steam's fossilize_replay processes is
compiled by Metal on the Mac (~70–100 ms), and Steam processes again after its shader updates for a
game and, for every game, after a launcher update that changes MoltenVK (the Venus driver identity is
a hash of MoltenVK's `pipelineCacheUUID`). Background processing does most of that while Steam is
idle; what is left shows as “Processing Vulkan shaders” when a game starts and can be skipped with
**Skip**. To turn it off: Steam → Settings → Downloads → Enable Shader Pre-caching (and/or Allow
background processing of Vulkan shaders).

In Gaming Mode, SteamOS starts reclaiming memory above 1 GiB for Steam's Vulkan shader
replayer and separately above 1 GiB for the launcher's replayer. These are soft thresholds,
not limits on Steam or games. Large archives can take longer to process.

Stock Steam keeps background processing off (`EnableShaderBackgroundProcessing` absent from
`~/.local/share/Steam/config/config.vdf` reads as 0). Before Steam starts,
`/usr/lib/steamac/steam-shader-defaults` (ExecStartPre of `steam.service`) writes
`"EnableShaderBackgroundProcessing" "1"` to the `ShaderCacheManager` block if there is no value yet,
once per Steam installation (marker `config/steamac-shader-defaults`), so a choice made in Steam's
settings stays. Launcher 1.4 shipped both settings off (`"DisableShaderCache" "1"`,
`"EnableShaderBackgroundProcessing" "0"`); on the first Steam start after updating, the script turns
both back on once, but only if both are still exactly those values.

Gaming Mode defaults the Steam UI to the virtual display's native resolution, including Retina,
instead of Steam's separate 1920 × 1080 UI cap. Before Steam starts,
`/usr/lib/steamac/steam-native-resolution` supplies a missing
`InstallConfigStore/Gamescope/EnableSteamNativeExternalResolution` value in `config.vdf`,
once per Steam installation (marker `config/steamac-native-resolution`). Existing values and
later choices in Steam are preserved, even if Steam removes the key. An existing 1080p cap
requires a new gamescope session (restart the VM); restarting Steam alone is not enough.
The global game resolution setting controls games separately; choosing 5120 × 2880 there does
not raise the Steam UI resolution. A game left on `Default` follows the UI, so to avoid raising
games' default GPU cost each account's missing/`Default` global game resolution is first set to
the former UI cap (1920 × 1080, or 1920 × 1200 for 16:10; smaller displays keep their preferred
mode), and the native UI is enabled only once at least one account has been handled: Steam creates
an account's config while it runs and keeps it in memory, so it can only be edited between Steam
runs. On a fresh install the native UI therefore starts with the Steam start after the first
sign-in (and a new gamescope session after that). While an account still has the cap set by the
launcher (recorded in `userdata/<account>/config/steamac-native-resolution`), the hook recalculates
it for the current virtual display only when Steam starts. Resizing the window or switching to
fullscreen does not update the cap until the next Steam start. Explicit global settings, including
`Native`, per-game overrides, and later changes (including removal of the key) are preserved.
If an account's config cannot be read, parsed, or written, the hook logs it and processes the other
accounts. If you sign in to another account for the first time while the native UI is already active,
games left on `Default` can run at native resolution until you restart Steam. The UI resolution
is bounded by the launcher's virtual-display size limit.

Steam's idle screensaver (Settings → Display → Screensaver in Game Mode) is off in the VM. After a
few minutes without input Steam puts its `Screensaver_uid<n>` window in front of a running game,
gamescope moves focus to it and the next clicks land in Steam until Escape. The launcher's mouse,
tablet and keyboard reset Steam's timer, but a game left alone on a long loading screen or played in
VR (headset input never reaches Steam) is idle to Steam; macOS keeps its own screensaver and display
sleep. Before Steam starts, `/usr/lib/steamac/steam-idle-screensaver` (ExecStartPre of
`steam.service`) writes `"IdleScreensaverACSeconds" "0"` and `"IdleScreensaverBatterySeconds" "0"`
(`InstallConfigStore/Software/Valve/Steam/System` in `config.vdf`; 0 = never) where they are
missing, once per Steam installation (marker `config/steamac-idle-screensaver`), so a screensaver
timeout chosen later in Steam's settings stays.

Per-title environment that a game needs from the driver it runs on is a default, not code:
`/usr/lib/steamac/steam-title-defaults` (also an ExecStartPre of `steam.service`) puts the required
`VAR=value` words in front of a title's Steam launch options (`%command%`).
PRAGMATA (3357650) uses `VKD3D_DISABLE_EXTENSIONS= VKD3D_SHADER_MODEL=6_6` to pass its startup
graphics check. Its entry checks for 64-bit buffer and image atomics and sparse 2D image residency
on the Venus device. KosmicKrisp can expose sparse 2D image residency starting with macOS 26.4,
so the default does not apply with this driver on macOS 26.0–26.3.
This combination was tested on an Apple M5 with KosmicKrisp.

Dragon's Dogma 2 (2054970) asks for D3D feature level 12_1, which vkd3d-proton derives from ROVs and
conservative rasterization — on Metal neither exists (conservative rasterization has no Metal API;
ROVs would need Metal's raster order groups mapped to `VK_EXT_fragment_shader_interlock`), and the
title only checks the level, so it is reported as `VKD3D_FEATURE_LEVEL=12_1 VKD3D_SHADER_MODEL=6_6`,
together with `VKD3D_DISABLE_EXTENSIONS=` (empty). KosmicKrisp's 64-bit atomics cover unsigned
min/max only, so `steam.service` keeps `VK_KHR_shader_atomic_int64` and
`VK_EXT_shader_image_atomic_int64` from every D3D12 title by default
(`Environment=VKD3D_DISABLE_EXTENSIONS=…` in its drop-in; a title whose shaders use another 64-bit
atomic would silently lose those pipelines, and vkd3d-proton reports shader model 6.6 from them), and
a title that fits gets them back in its own launch options. The default is Steam's inherited
environment, not a `gfx.txt` line: `steam-launch-wrapper` sets every variable of
`$XDG_RUNTIME_DIR/steam/env/gfx.txt` and then `~/.config/steam/env/gfx.txt` over the game's
environment, launch options included, so a `VKD3D_DISABLE_EXTENSIONS` written there wins for every
title. An entry applies only where the Venus device advertises the features it needs (DD2's: the
64-bit atomics, Apple8/M2 and later) and is taken back, restoring the previous launch options, when
a later Steam start finds them gone (driver switched to MoltenVK, disk moved to an M1); a failed
probe changes nothing. An existing value is only prefixed, never replaced, a value without
`%command%` is left alone, and an edit made in Steam after ours wins (marker
`~/.config/steamac/title-defaults.json`, which also keeps the previous value).
Profile `env` words override the built-in entry; without a profile override, DD2 keeps the feature-gated default.

SteamOS takes the Mac's time zone and 12/24-hour clock format (Settings > General
**Use the Mac's time zone and clock format**, on by default, applies on the next start).
On every boot the launcher adds `steamac.tz=<IANA zone of the Mac>` (`TimeZone.current`) and
`steamac.clock24=0|1` (the localized `j` hour template, honoring macOS's **24-hour time** switch).
The initramfs points `/etc/localtime` at the zone (`timedatectl`, Steam's Time zone setting via
`steamos-set-timezone`, and Steam's clock). `/etc/steamac/mac-timezone` remembers the last applied
zone; a different zone chosen inside SteamOS stays (until it is the Mac's zone again).
Before Steam starts, `/usr/lib/steamac/mac-clock-format` updates `b24HourClock` in the account's
`userdata/<account>/config/localconfig.vdf`, at
`UserLocalConfigStore/Software/Valve/Steam/FriendsUI/FriendsUIJSON`. This is Steam's
Settings → Time and date → 24-hour clock toggle, not a client-wide setting: on a new disk the file
does not exist before sign-in, so it is applied on the first Steam start **after sign-in**.
Desktop Mode gets `[Formats] LC_TIME` in `~/.config/plasma-localerc` (`en_GB.UTF-8` for 24-hour,
`en_US.UTF-8` for 12-hour; this also selects the time/date locale). Last applied values and
independent user overrides are kept in `~/.config/steamac/mac-clock24.json`: changing the format
in Steam or Plasma stops following the Mac for that setting, without changing the other.
With the launcher setting off, no zone or format is touched. A test can explicitly supply
`--cmdline "console=hvc0 rootwait steamac.clock24=0"` (or `1`) without changing macOS settings.

Boot and shutdown progress does not disappear before `ready`: the first click or keypress in the
window collapses the full-screen overlay into a progress pill at the bottom center (stage,
percentage, bar, detail line such as `378 / 564 MB · 1.9 MB/s`; input reaches the guest). Clicking
the pill or View → Show Boot Progress expands it again; with the overlay disabled (Settings >
General), the pill appears immediately. While a new disk is being prepared or the Steam client is
being downloaded / installed, clicks and keypresses do not collapse the overlay, and an overlay
previously collapsed by clicking expands automatically (`overlay: expanded for
steam-download`); one collapsed via View → Show Boot Progress remains a pill until `ready`. Before
`ready`, the window title repeats the stage: “FX Steam Launcher — Downloading Steam update 70%”,
“— Starting Steam…”, “— Shutting down…”. The log records `overlay: collapsed to pill (click)` /
`expanded from pill`. After `ready`, if the window has had no picture for ≥ 3 s (scanout is off, or
no frame has arrived after scanout was set or resized), or the displayed frame has been black for
≥ 5 s (sparse sampling of 64 × 40 points, brightness < 8/255 for ≥ 99.5%, no more than 4 times a
second, ~3 µs), and the focus is not in a game and the guest is not asleep / paused / suspended,
the pill says “Waiting for SteamOS to draw…” with the reason, agent heartbeat, and VM CPU usage;
it disappears on the first non-black frame (`no-picture: shown after 5.0 s (black picture …)` /
`hidden after … (first non-black frame)`). Test:
`work/out/steamac-vm --selftest-pill --selftest-out DIR`.

While a game has focus (`focus game <appid>`), if the guest sends no GPU commands for 2 s (the
virtio-gpu control queue and Venus rings — `krun_gpu_get_activity` counters), a card saying “Still
working — loading or compiling shaders…” appears over the last frame with VM CPU usage; if the
guest agent has also stopped sending heartbeats (> 5 s), it says “SteamOS is not responding…”
(this applies regardless of focus). An idle Steam interface sends no GPU commands for minutes and
does not trigger the indicator. It disappears on the very next GPU command or when focus leaves the
game; every occurrence is logged (`stall: gpu idle 3.1 s (guest alive, …)`). With `--perf-stats`, a line
`perf: gpu ctrl/s=… ring/s=… longest-idle=…` is added every 5 s. Disable it in Settings > General. The agent runs in each
gamescope session (gaming and Desktop Mode): when a session ends (Switch to Desktop, Return to Gaming
Mode), no heartbeat is expected until the new session's agent sends one; while the VM is suspended or
asleep the indicator is off, and after resume, guest wake, and Mac sleep, idle and heartbeat timers
start over. Each check measures GPU idle time and heartbeat age at one instant, so a check the Mac
itself delayed (paging, a busy main thread) does not age only the heartbeat into “not responding”
(STEAMAC-8). The Reclaim Disk Space confirmation, error and result dialogs are sheets or separate windows, not
modal loops that stop the main queue (which delivers heartbeats) while SteamOS runs.

| Keys in the window | |
|---|---|
| Ctrl+Cmd+F | full screen (macOS turns on Game Mode: Info.plist declares a game — `LSApplicationCategoryType` `public.app-category.games`, `GCSupportsGameMode`, `LSSupportsGameMode`; `gamepolicyd` logs “Game mode status is now on”) |
| Ctrl+Cmd+G | manually capture / release the mouse |
| Ctrl+Cmd+P | toggle Apple's Metal Performance HUD (FPS, frame interval, GPU time, memory); also View → Show Metal Performance HUD and Settings > Display. Enabling the HUD asks for confirmation and takes effect at the next VM boot. Turning it off hides it immediately; restart to unload the library. Apple's HUD has crashed the VM with both MoltenVK and KosmicKrisp, even with the overlay hidden (STEAMAC-KG/59/7K/7Q/9X/9Y). Settings > General > Log frame-pacing statistics records guest display timing (not game FPS) without the HUD. Crash reports carry the requested and effective HUD state, whether its library was injected, and the driver |
| Ctrl+Option | release the captured mouse |
| close window | shut down the guest (power button) |

If the macOS crash report shows Apple's HUD on the crashing thread, the launcher turns it off
for subsequent boots. You can enable it again in Settings > Display. If Metal's compiler is denied
access to its module cache, restart the VM to use a separate cache until the next macOS update.

Mouse (`--mouse auto`, by default): the SteamOS cursor follows the Mac cursor precisely, and the Mac
cursor is hidden over the picture so only gamescope's cursor shows (it reappears over the black bars,
the clickable progress pill and "Report…" link, menus and other windows, while booting, paused or
asleep, and outside the window). gamescope
(gaming mode) does not accept absolute coordinates, so the launcher moves it with relative deltas
without acceleration, in pixels of the surface gamescope shows: the agent sends its size with each
focus line (`focus steam 1920x1200` when Steam's Settings > Display > Resolution is not the native
one, so its UI is smaller than the display and scaled up), and the launcher maps the window onto that
surface as gamescope scales it into the display (`--selftest-pointer`). When a game has focus in the
guest (the agent sends `focus game <appid> <w>x<h>`), the
first click captures the mouse (relative movement for mouse-look); Ctrl+Option releases it. On
returning to Steam, capture is released automatically. **Mouse** menu:
- **Capture Mouse in This Game** — auto-capture for the current game (saved by appid);
- **Auto-Capture Mouse in Games** — default for all games;
- **Capture / Release Mouse Now** — same as Ctrl+Cmd+G.

These and all other settings are in the [**Settings** window](settings.md#settings-window), domain
`es.fxgam.steamac` (`defaults read es.fxgam.steamac`); on first launch they are copied once from
the previous domain `dev.steamac.vm`. Metal stores the shader cache by app identifier, so after
changing the identifier, the first launch of games compiles shaders again (one “cold” start).
`--auto-capture on|off` overrides the default for one launch.
`--mouse tablet` — absolute tablet (gamescope ignores it, so only for other guest compositors),
`--mouse capture` — always capture on click.

Guest access: `ssh -p 2222 steamos@127.0.0.1`, password `steamos` (change via
`STEAMOS_PASSWORD=... scripts/build-image.sh disk`). The hvc0 console is in the terminal running
`run.sh`.

SSH is toggled with one switch: **Settings → Advanced → Enable SSH** (or `--ssh-port N` /
`--no-ssh`). On each boot the launcher passes `steamac.ssh=0|1`: with 0, the Mac port is not opened
at all (gvproxy without forwarding), and initramfs masks sshd in SteamOS. By default SSH is enabled
in the dev launcher (`work/out/steamac-vm`, `./run.sh`, port 2222) and disabled in
`FX Steam Launcher.app` (the `SteamacReleaseDefaults` key in Info.plist, set by `bundle.sh`). When
enabled, the launcher generates a password for user `steamos` (20 characters, SecRandomCopyBytes),
stores it in the Keychain separately for each disk (by its GPT GUID), and on the next boot passes
only its SHA-512 crypt hash to the guest (“config payload” disk, `steamac.config=1`; the guest
responds `config applied`). Settings shows the user, password (Show/Copy), ready-to-use command
`ssh -p … steamos@127.0.0.1`, status “applied / will apply on next start”, and **Regenerate Password**;
in the dev launcher, the password is generated only via the button (Docker-built disks keep
`steamos`). Disks created in the app receive a password only this way — they have no default
password. From the terminal, `steamac-vm --ssh-password <disk>` prints the user, password, and
status.

## Proton FX (experimental)

[`proton-fx`](../guest/proton-fx/proton-fx) makes a separate copy of **Proton Experimental
(ARM64)** without modifying Steam's stock tool. It replaces the x64 entry stubs of Wine's
`GetCurrentThreadId` and `TlsGetValue` with native x64 code so those calls don't leave translated
code. `TlsGetValue` still calls the ARM64EC implementation for indices of 64 or more. Both
signatures must match for the build to proceed.

1. Install Proton Experimental (ARM64) in Steam. Copy `guest/proton-fx/proton-fx` to the guest
   (using SSH, above, or the shared folder) and run `python3 proton-fx build` as the Steam user.
   Allow about 2 GB for the copy, plus another 2 GB temporarily when updating it.
2. Restart Steam and choose **Proton Experimental ARM64 + FX patches** in the game's
   **Properties → Compatibility**. To switch back, choose the stock tool in the same menu.
3. Run `python3 proton-fx status` to see whether the copy still matches stock. After Steam
   updates Proton, quit any games using the FX tool and rerun `build`. To uninstall the copy,
   switch games back to stock, quit them, run `python3 proton-fx remove`, and restart Steam.
   The script refuses to replace or remove an existing directory it doesn't manage.

To compare behavior, build
[`fxtest.c`](../guest/proton-fx/test/fxtest.c) with
`x86_64-w64-mingw32-gcc -O2 -o fxtest.exe guest/proton-fx/test/fxtest.c`
and run it under both tools. The program output should match except for `TIMING` lines.

## D3DMetal (GPTK)

The normal build includes the Neptune client in the guest layer and the Intel worker and adapter
in the app. It does not need or redistribute Apple's framework. [Enable GPTK in Settings](settings.md#gptk).
For a build without a SteamOS disk, run `./build.sh guest-artifacts` then `./build.sh host`.
`./build.sh d3dmetal` only rebuilds components; rebuild the layer and app to package them.

For [Windows Vulkan and D3D9/10](../guest/neptune/dozen/README.md), set `DXIL_DLL` and `DXIL_X86`
before running `./build.sh d3dmetal`. The diagnostic runner uses `work/out/gptk` when present
and the standard D3D11/12 payload otherwise. Shut down the VM first.
```sh
D3DMETAL_FRAMEWORK_PATH="/path/to/D3DMetal.framework" \
  sh scripts/test/run-d3dmetal-vm.sh "/path/to/steamos.img" work/out
```

## Experimental: CPU-side tuning for games bound by one thread

A game translated by FEX under Proton is often limited by one thread handing work to others
thousands of times a second. These tuning options are experimental; compare them one at a time
on your own game and Mac.

**Idle polling (guest kernel patch 0009).** Under libkrun, a sleeping vCPU's host thread is parked;
waking it costs an interprocessor interrupt (IPI) and a host thread wakeup. An idle vCPU can poll
instead, allowing another CPU to wake it without either cost. `idle_poll_us=N` sets the maximum
polling window in microseconds. A vCPU polls only if more than half of its last eight idle periods
were shorter than that window; it returns to sleep if no work arrives. `idle_poll_cpus=N` caps the
number of vCPUs that may poll at once. Both default to `0`: polling off, no cap. Change either on
the kernel command line or at run time as root in `/sys/module/kernel/parameters/`.

In one adaptive prototype test (Noita, M5 Max, 8 vCPUs, KosmicKrisp), polling off gave an estimated
56–58 FPS at 3.1–3.3 host cores; 200 µs gave 60 FPS at 4.6–4.7 cores, or 4.1–4.2 with a four-vCPU
cap. Those were two eight-second runs per setting with unmatched scenes, not a battery or
long-session measurement. `guest/kernel/smoke-test.sh` checks behavior under QEMU TCG with a
wider 1 ms window; it cannot measure wakeup latency or CPU cost under libkrun.

Earlier measurements used a prototype that polled before **every** sleep, not the adaptive policy
above. In Schedule I (Unity, x86-64, Proton Experimental ARM64, M5 Ultra, 8 vCPUs, KosmicKrisp),
the prototype reduced rescheduling IPIs from about 44,000 to 4,700 per second and a
cross-CPU `perf bench sched pipe` round trip from 16.0 to 6.7 µs. Its host CPU cost was:

| Prototype `idle_poll_us` | Host CPU of the VM | Main thread's time in the kernel |
|---|---|---|
| 200 | 731–757 % | 5–6 % |
| 100 | 649–672 % | 6 % |
| 50 | 542–615 % | 7–8 % |
| 0 (off) | 458 % | 14 % |

The guest was busy on 2.9–3.5 of its 8 CPUs in each row. The rows came from 7, 2, 5 and 1
measurement windows of 12–20 s in one session; one 25 µs window gave 527 % and 9 %.
At 200 µs, vCPUs the guest counted as idle still used about 40 % of a host core each; the
performance cluster ran at about 4.24 GHz instead of its 4.61 GHz top state. Whether 100 µs
changed that was not measured.

**The kernel's own scheduler instead of `scx_lavd`.** SteamOS starts a sched_ext scheduler
(`scx.service`). `systemd.mask=scx.service` on the kernel command line leaves the kernel's
EEVDF scheduler in charge. Alternating between the schedulers in one session with the earlier
200 µs polling prototype, EEVDF reduced the game's main thread's kernel time from 17.7–19.7 %
to 9.7–10.7 %, the pipe round trip from 7.15 to 3.43 µs, and rescheduling IPIs from 4,200–4,500
to 520–750 per second.

**Transparent huge pages.** The guest kernel defaults to `madvise`. In Schedule I only 174 MB
of the game's 3.2 GB of anonymous memory were in huge pages. `transparent_hugepage=always`
changes that policy; a player noticed a small difference, but the effect on returning unused
memory to macOS was not measured.

The launcher adds none of these tuning arguments. `--cmdline` replaces its default
`console=hvc0 loglevel=4 rootwait`; the launcher still fills in its own arguments, including
`fsck.repair=yes` and the `steamac.*` settings, unless the supplied string sets them. For example:

```sh
./run.sh --cmdline "console=hvc0 loglevel=4 rootwait systemd.mask=scx.service transparent_hugepage=always idle_poll_us=100 idle_poll_cpus=4"
```

## Creating the SteamOS disk without Docker

The app user does not need Docker: the launcher creates the disk itself — through the setup
assistant's **Install SteamOS** at first launch or **Settings → Advanced → Create New Disk…** (Set Up:
location with the space it needs, Steam client and crash reports, with the stable/rc branch, home size and
password for user `steamos` under Advanced; then Valve's license; then the installation with its phase,
progress, time left, Stop, and Resume). Only stable
and rc are offered: beta/preview/main may use Valve's development signing key, which is not trusted
by the launcher. A saved unsupported branch falls back to stable and is logged. The same
without a window:

```sh
work/out/steamac-vm --create-disk ~/steamos.img [--branch stable] [--home-gib 64] [--password PW] [--keep-cache] [--accept-eula]
```

Nothing is downloaded until the user accepts Valve's terms: “End User License Agreement for
SteamOS and Steam Client Back-Up Image” (the same text as on the Steam Frame image page,
`https://store.steampowered.com/steamos/download/?ver=steamframe`: personal use only, no
redistribution) and the Steam Subscriber Agreement. In the window this is a checkbox with links
to both texts — Create is unavailable without it; on the command line it is `--accept-eula`,
without which `--create-disk` prints the links and exits with code 2. Acceptance (date and
agreement URL) is stored in the settings domain and remains valid until the agreement URL in the
code (`SteamOSLicense.eulaURL`) changes.

External APFS, Mac OS Extended, and exFAT volumes can hold the disk; APFS is recommended. FAT32/MS-DOS is
rejected before downloading because of its 4 GiB per-file limit (the temporary rootfs alone is 10 GiB), and
so are NTFS, network filesystems and unknown filesystem drivers (STEAMAC-8S: an NTFS driver refused the
92 GB disk with “File too large” after an hour of downloading); a late file-size refusal is explained and
logged, not sent to Sentry.
Read-only volumes and folders you can't write to are also rejected. Unlike APFS, exFAT has no sparse files: it needs space for the
full selected disk size plus the temporary rootfs, even before games are installed. There the download cache also costs far
more than its ~4.4 GB of data: macOS keeps each chunk file's provenance attribute in an extra `._` file, and every file and
folder occupies whole clusters (128 KiB on a 2 TB drive), about 28 GB in all. The launcher checks this space before
reconstructing the rootfs, and on exFAT deletes the chunk cache before allocating the disk when the volume would otherwise
be too full (`--keep-cache` keeps it and needs room for both).
Expected location failures (an existing destination, busy cache, read-only volume, missing write permission,
full volume, disconnected drive, a destination or cache folder that disappears during creation (including
the whole destination folder vanishing before the disk is written, STEAMAC-CR), or
filesystem I/O error) are logged with guidance, not sent as errors to Sentry,
including failures after creation has started. Metadata/bundle connectivity failures (offline, DNS, timeout,
connection loss, and system TLS rejection) follow the same policy as exhausted desync download retries,
including a timeout while reading a chunk's HTTP response body (STEAMAC-92), and so does a metadata response
that is not JSON (empty, truncated, an HTML portal or proxy page) or an HTTP rejection, logged with its HTTP
status, Content-Type, length and first 160 bytes (STEAMAC-AQ: `NSCocoaErrorDomain 3840` from `stable.json`;
valid JSON with an incompatible schema still reports). If desync cannot store a
chunk in the cache (`invalid argument` on an exFAT cache, STEAMAC-90/91), the log records the failing
cache shard's state (mode, entry and temporary-file counts, read errors) for diagnosis.
HTTPS certificate validation is never bypassed. Unexpected creation and bundle-signature failures still report,
with the original technical diagnostic in event details. If the bundled desync is missing, unreadable or
not executable (STEAMAC-8K), the window explains that the installation is incomplete: reinstall from the
official DMG into Applications and check security software. One warning per installation records
translocation, desync's presence and permissions, the code-signature result and bundle-relative
Resources names and sizes; the bundle's absolute path stays in the local log and no crash-report dialog opens.
The warning also records whether the bundle, `Contents` and `Resources` still exist (type and errno): an
app moved, deleted or replaced while running loses all three (STEAMAC-AE), so the guidance asks to quit
FX Steam Launcher completely before replacing or moving it, then reopen it from Applications.
The launcher logs the target/cache filesystem type. A chunk-cache rename collision is retried once with a
single worker and no cache. A rootfs hash mismatch is checked again with a sequential read to distinguish bad
sparse-extent metadata from bad file bytes. If the bytes are bad, the temporary rootfs and chunk cache are
deleted and downloaded again once, serially without a cache; both disk slots are cleared before retrying.
A second integrity failure remains reportable; no disk is published without matching the signed manifest.
It records the sequential SHA-256 and the first 1 MiB block where a source reread differs from rootfs-A
(offset and both block digests), so unstable reads can be told from copy errors (STEAMAC-9F/9H).
Disk creation compares the partition table read back with what it wrote, both in the private file and
after publishing the disk. A difference (STEAMAC-6J, exFAT), or a reconstructed rootfs that disappears
before the disk is allocated (STEAMAC-68), stays reportable with file identities and the differing GPT
fields; the window suggests Disk Utility First Aid or another drive.

If a download cannot reach Valve securely, the window explains that a VPN, proxy, or network filter
may be interfering: try disabling it or using another network. Update checks give the same advice
for GitHub. Technical details stay in the launcher log. HTTPS uses macOS's standard certificate
validation and TLS settings; the pinned Valve CA below verifies the downloaded bundle, not HTTPS.

`rc` stays available, but Valve sometimes signs its latest build with the development key
`steamos-dev-images` instead of the production CA. That build is not accepted: the launcher explains
that it cannot verify this development signature and asks you to choose `stable` or try again later.
This expected rejection is logged only; all other signature failures still report to Sentry.

1. `https://steamdeck-atomupd.steamos.cloud/meta/holo/steamos/aarch64/vr/<branch>.json` → the latest
   candidate (`update_path`, `chunks_store_path`).
2. The `.raucb` (~2 MB) is downloaded; Security.framework verifies its CMS signature only against
   Valve's pinned CA `CN=steamdeck-images` (`scripts/keys/steamdeck-images.pem`, SHA-256 fingerprint
   embedded in the code); the system trust store is not used. A custom squashfs reader (using zstd
   from the pinned zstd release, `fetch-zstd.sh`) extracts `manifest.raucm` and `rootfs.img.caibx`;
   `compatible=steamos-aarch64`, the version, and the slot size are checked.
3. Official desync (`fetch-desync.sh`, pinned version and sha256) assembles the 10 GB `rootfs.img`
   from Valve's chunk stores (~4.4 GB of data); the chunk cache is `desync/` in
   `~/Library/Caches/es.fxgam.steamac` for a disk on the home volume, otherwise in `<disk>.cache` next
   to the disk (an external drive then needs no internal space for it; the folder is removed after
   success), so Stop/Resume (or rerunning the command after Ctrl+C) continues where it left off; a
   complete `<disk>.rootfs-tmp` left by an attempt that failed later is deleted first (desync never
   reuses it, and it would take its space twice). One creation per cache at a time: a second one (another
   window or `--create-disk`) stops with “another SteamOS disk is being created” (`flock` on
   `creation.lock` in the cache folder) instead of sharing the chunk cache and temporary files.
4. A sparse disk file: protective MBR + GPT (primary and backup, CRC32) with exactly the names,
   order, types, sizes, and alignment of `scripts/steps/40-disk.sh`, and random PARTUUIDs. In one
   pass, `rootfs.img` is hashed (sha256 must match the signed manifest), and nonzero blocks of 16
   KiB are written to rootfs-A and rootfs-B; the other partitions are zeros. The disk appears
   under its final name only after all checks. Existing files are not overwritten; on exFAT,
   which lacks atomic exclusive rename, the launcher checks the destination while holding its
   creation lock, then renames it. Do not create or move another file to that same destination
   with a non-launcher program during creation: that check and rename are not atomic against it.
5. `<disk without .img>.provision.img` is placed alongside it — cpio newc containing
   `provision.env` (build, PARTUUIDs, SHA-512 crypt password hash, machine-id) and `rootfs.caibx`
   (format: “Payload v1” in the provisioning contract). While this file exists, the launcher
   attaches it read-only (vdc) and adds `steamac.provision=1`: initramfs formats
   esp/efi-X/var-X/home, makes the rootfs-B fsid unique, writes partsets/bootconf/bootenv/var,
   and reports `provision done` — the launcher then removes the payload; subsequent boots do not
   use it.

Space on sparse-capable volumes: ~20 GB on the disk volume during creation (~9 GB afterward), plus ~6 GB of cache.
desync preallocates the full 10 GiB temporary rootfs on macOS, even on APFS; only the two destination slots stay sparse.
The preflight estimate includes this allocation and a safety margin (~27 GB total for SteamOS 20261007).
The cache is deleted after success unless `--keep-cache` is specified.
Checks: `work/out/steamac-vm --selftest-provision` —
GPT against the Docker-built disk (`work/out/steamos.img` is opened read-only;
`--reference-disk IMG`), CMS/squashfs against the `work/cache/rootfs` cache, cpio, SHA-512 crypt.
The self-test also checks network messages, log-only network/filesystem failures, unexpected-error reporting,
and sparse/sequential rootfs copying into both slots. To exercise an actual TLS failure without sending events,
point `STEAMAC_PROVISION_TEST_TLS_URL=https://localhost:PORT/` at a local server with an untrusted
certificate when running `--selftest-provision`; it prints the message and checks that no report is produced.

## Distribution (DMG)

`host/launcher/dist.sh` turns the built `work/out/FX Steam Launcher.app` into the downloadable
`work/out/dist/FX-Steam-Launcher-<version>.dmg` (the app + a link to `/Applications`). A copy of the
bundle without the `SteamacBuildOut` key (the path to this build tree) is re-signed with Developer ID,
hardened runtime, and a secure timestamp, inside-out: first all loose nested Mach-O files
(`Frameworks/*.dylib`, helper programs in `Resources`, Sparkle's `Autoupdate`), then nested bundles
deepest first (Sparkle's `Updater.app`, `Sparkle.framework`), then the bundle with `steamac-vm.entitlements` (hypervisor,
disable-library-validation, and audio-input — without the latter, hardened runtime silently blocks the
microphone). The app is notarized and stapled, then the DMG is signed, notarized, and stapled —
Gatekeeper allows it through even offline (the usual “downloaded from the Internet” prompt still
appears on first launch).

```sh
host/launcher/build.sh      # fresh bundle
host/launcher/dist.sh       # signing, notarization, DMG
```

A notarytool profile must be stored in Keychain once:
`xcrun notarytool store-credentials steamac-notary --apple-id <Apple ID> --team-id V25VKGTW55
--password <app-specific password>`. Variables: `STEAMAC_SIGN_IDENTITY` (by default, the only
“Developer ID Application” in Keychain), `NOTARY_PROFILE` (by default, `steamac-notary`);
`--no-notarize` — signing only, for local checks (Gatekeeper will reject a downloaded copy).

Licenses: `bundle.sh` puts all third-party license texts for bundled components and the
`THIRD-PARTY-NOTICES.txt` index (component, version, SPDX, location in the bundle, sources; generated
by `host/launcher/licenses.sh` from the staged resources, including libkrun crates and Go modules from
gvproxy/desync) in `Contents/Resources/licenses`, plus the project's `LICENSE` and `NOTICE` in
`licenses/steamac/`. `dist.sh` calls `scripts/gpl-sources.sh` and places
`work/out/dist/FX-Steam-Launcher-<version>-gpl-sources.tar` alongside the DMG — the complete source
code of GPL components (the kernel with patches and configuration, busybox from the Debian snapshot,
dosfstools, e2fsprogs, btrfs-progs, build scripts, `README.txt`); attach it to the GitHub release
alongside the DMG. For an older release: `scripts/gpl-sources.sh v1.2`.

In-app updates ([Update check](privacy-and-updates.md#update-check)): `dist.sh` adds `SUFeedURL` (`SPARKLE_FEED_URL`, by default
`https://fxgl.github.io/steamac/appcast.xml`), `SUPublicEDKey` (`SPARKLE_PUBLIC_KEY`, by default fxgl's
release key `ML1BKHcTTwKlVSLtTdMvyk7Fhwg35VN1nUp+o4fezt8=`, pinned in `dist.sh`: installed copies accept
only updates it signed), `SUVerifyUpdateBeforeExtraction`, and `SURequireSignedFeed`; a notarized build
fails unless the Keychain holds that key's private half (`generate_keys -p` prints its public half). The
EdDSA key pair was created once with `host/launcher/.build/artifacts/sparkle/Sparkle/bin/generate_keys` (Sparkle's tools
come with the SwiftPM package, the same version as the embedded framework): the private key stays in the
login Keychain, never in the repository or CI. Back it up offline (`generate_keys -x <file>`;
`generate_keys -f <file>` imports it on another Mac): without it, no update can reach installed copies
any more. `build.sh` sets `CFBundleVersion` to `CFBundleShortVersionString` (Sparkle orders versions by it).
A release, in this order (the feed must never point at assets that are not uploaded yet):

```sh
host/launcher/dist.sh
gh release create v<version> work/out/dist/FX-Steam-Launcher-<version>.dmg \
    work/out/dist/FX-Steam-Launcher-<version>-gpl-sources.tar --notes-file <notes.md>
host/launcher/appcast.sh    # docs/appcast.xml, delta updates attached to the release
git commit -m "appcast: <version>" docs/appcast.xml && git push    # GitHub Pages publishes the feed
```

`appcast.sh` checks that the release's DMG is the local one (same size), then runs Sparkle's
`generate_appcast` on `work/out/updates` (the archives of earlier versions; the feed is taken from
`docs/appcast.xml`): the new item with the DMG's EdDSA signature, the minimum macOS from
`LSMinimumSystemVersion`, the release notes of the GitHub release (Markdown, embedded) and the download
URL on that release; delta updates from up to 3 earlier versions whose DMGs are in `work/out/updates`
(the kernel and most helpers rarely change), renamed without spaces (GitHub renames such assets) and
uploaded to the release; the whole feed signed. Further arguments go to `generate_appcast`, e.g.
`--phased-rollout-interval 86400` (the update reaches users over 7 days) or `--critical-update-version ''`.
Never edit `docs/appcast.xml` by hand: its signature covers the whole file. A local end-to-end test:
`dist.sh --no-notarize` with `SPARKLE_FEED_URL=http://127.0.0.1:8765/appcast.xml` and
`SPARKLE_PUBLIC_KEY=<test key>` for two versions, `SPARKLE_KEY_FILE=<test private key>
host/launcher/appcast.sh --local http://127.0.0.1:8765` after each, and
`python3 -m http.server 8765` in `work/out/updates-local`.
