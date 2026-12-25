#!/bin/bash
# Step 30 (builder container): work/out/steamac-layer.img
# Read-only erofs image; its usr/ becomes the top lowerdir of the guest /usr
# overlay (lowerdir=<layer>/usr:<rootfs>/usr), see guest/initramfs/init.
# Contents: guest/layer/usr (steamac files) + work/out/mesa-venus/usr (Venus
# ICDs, the patched zink GL stack and the x86_64 fault reporter from
# guest/mesa; required unless ALLOW_NO_VENUS=1) + the direct Neptune payload
# from guest/neptune + the fx-progress-agent binary built by step 25.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${STEAMAC_WORK:-$REPO/work}
. "$REPO/scripts/config.env"

OUT=$WORK/out/steamac-layer.img
VENUS=$WORK/out/mesa-venus
ST=$(mktemp -d)
trap 'rm -rf "$ST"' EXIT

cp -a "$REPO/guest/layer/usr" "$ST/usr"

if [[ -d $VENUS/usr ]]; then
    cp -a "$VENUS/usr/." "$ST/usr/"
    [[ -f $ST/usr/lib/steamac/x86_64/fault-report.so ]] \
        || { echo "[layer] $VENUS lacks usr/lib/steamac/x86_64/fault-report.so: rebuild guest/mesa (x86 step)" >&2; exit 1; }
    venus_info=$(cd "$VENUS/usr" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
    echo "[layer] included Venus tree from $VENUS ($venus_info)"
elif [[ ${ALLOW_NO_VENUS:-} == 1 ]]; then
    venus_info="ABSENT (ALLOW_NO_VENUS=1)"
    echo "[layer] WARNING: $VENUS/usr missing, building layer WITHOUT Venus (ALLOW_NO_VENUS=1)" >&2
else
    echo "[layer] $VENUS/usr missing: build guest/mesa first (or ALLOW_NO_VENUS=1 for a test layer)" >&2
    exit 1
fi

# DXMT for the launcher's D3D11 on Metal setting (steam-gfx-path): DXMT's PE dlls (Wine builtins:
# d3d11, dxgi, d3d10core, winemetal) and the wmtr guest client winemetal.so, staged in $WORK/out/dxmt by
# host/dxmt/build.sh. Optional: without it the layer does not offer DXMT.
DXMT=$WORK/out/dxmt
dxmt_info=ABSENT
for arch in x86_64 aarch64; do
    if [[ -f $DXMT/$arch-unix/winemetal.so ]]; then
        install -d "$ST/usr/lib/steamac/dxmt/$arch-windows" "$ST/usr/lib/steamac/dxmt/$arch-unix"
        for f in d3d11 dxgi d3d10core winemetal; do
            install -m 0644 "$DXMT/$arch-windows/$f.dll" "$ST/usr/lib/steamac/dxmt/$arch-windows/$f.dll"
        done
        install -m 0644 "$DXMT/$arch-unix/winemetal.so" "$ST/usr/lib/steamac/dxmt/$arch-unix/winemetal.so"
    fi
done
if [[ -d $ST/usr/lib/steamac/dxmt ]]; then
    dxmt_info=$(cd "$DXMT" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
    echo "[layer] included DXMT from $DXMT ($dxmt_info)"
fi

# Only the direct Neptune client for D3D11/12; no Dozen or host framework files.
NEPTUNE=$WORK/out/neptune-payload
neptune_target=$ST/usr/lib/steamac/neptune-payload
for f in x86_64-windows/{d3d11,dxgi,d3d12,nptunix}.dll aarch64-windows/nptunix.dll aarch64-unix/nptunix.so; do
    [[ -f $NEPTUNE/$f && -s $NEPTUNE/$f && ! -L $NEPTUNE/$f ]] \
        || { echo "[layer] missing or invalid $NEPTUNE/$f: run guest/neptune/build.sh" >&2; exit 1; }
    install -D -m 0644 "$NEPTUNE/$f" "$neptune_target/$f"
done
neptune_info=$(cd "$neptune_target" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
echo "[layer] included Neptune from $NEPTUNE ($neptune_info)"

# Fossilize's replayer for steam-shader-precache (pipelines compiled into the Mac's caches while no
# game runs), staged in $WORK/out/fossilize by guest/fossilize/build.sh. Optional: without it the
# service exits at once.
FOSSILIZE=$WORK/out/fossilize
fossilize_info=ABSENT
if [[ -x $FOSSILIZE/usr/lib/steamac/fossilize-replay ]]; then
    install -m 0755 "$FOSSILIZE/usr/lib/steamac/fossilize-replay" "$ST/usr/lib/steamac/fossilize-replay"
    fossilize_info=$(sha256sum "$FOSSILIZE/usr/lib/steamac/fossilize-replay" | cut -c1-16)
    echo "[layer] included fossilize-replay from $FOSSILIZE ($fossilize_info)"
fi
[[ -x $ST/usr/lib/steamac/steam-shader-precache ]] \
    && grep -q '^ExecStart=/usr/lib/steamac/steam-shader-precache$' "$ST/usr/lib/systemd/user/steamac-shader-precache.service" \
    && [[ -L $ST/usr/lib/systemd/user/gamescope-session.target.wants/steamac-shader-precache.service ]] \
    || { echo "[layer] steam-shader-precache (script, steamac-shader-precache.service, gamescope wants) missing" >&2; exit 1; }

AGENT=$WORK/cache/progress-agent/${STEAMAC_GUEST_MODE:-docker}/fx-progress-agent
[[ -x $AGENT ]] || { echo "[layer] $AGENT missing: run step 25 (scripts/build-image.sh layer does)" >&2; exit 1; }
install -m 0755 "$AGENT" "$ST/usr/lib/steamac/fx-progress-agent"
for target in gamescope-session.target plasma-session.target; do
    [[ -L $ST/usr/lib/systemd/user/$target.wants/fx-progress-agent.service ]] \
        || { echo "[layer] fx-progress-agent.service is not wanted by $target" >&2; exit 1; }
    [[ -L $ST/usr/lib/systemd/user/$target.wants/fx-clipboard-agent.service ]] \
        || { echo "[layer] fx-clipboard-agent.service is not wanted by $target" >&2; exit 1; }
done
# Desktop Mode: our plasma-session.target replaces the Frame's VR desktop target
# (SteamVR units are masked); gamescope-session runs the nested desktop, whose
# Steam autostart keeps the selected client.
[[ -f $ST/usr/lib/systemd/user/plasma-session.target && -f $ST/usr/lib/systemd/user/steamac-nested-desktop.service ]] \
    && ! grep -q '^Wants=.*steamvr' "$ST/usr/lib/systemd/user/plasma-session.target" \
    && grep -q 'steamac-nested-desktop.service' "$ST/usr/lib/steamos/gamescope-session" \
    && grep -q '^Exec=/usr/lib/steamac/steam-client --desktop' "$ST/usr/lib/steamac/desktop-xdg/autostart/steam.desktop" \
    || { echo "[layer] Desktop Mode units (plasma-session.target, steamac-nested-desktop.service, Steam autostart) missing" >&2; exit 1; }
# Same binary, root mode: started by udev for the launcher's fx.clock port.
grep -q 'fx-progress-agent clock-sync' "$ST/usr/lib/systemd/system/fx-clock-sync.service" \
    && grep -q 'fx-clock-sync.service' "$ST/usr/lib/udev/rules.d/70-fx-progress.rules" \
    || { echo "[layer] fx-clock-sync.service / its udev rule missing" >&2; exit 1; }
# Same binary, root mode: the gamepad, started by udev for the launcher's fx.pad port.
grep -q 'fx-progress-agent pad$' "$ST/usr/lib/systemd/system/fx-pad.service" \
    && grep -q 'fx-pad.service' "$ST/usr/lib/udev/rules.d/70-fx-progress.rules" \
    || { echo "[layer] fx-pad.service / its udev rule missing" >&2; exit 1; }
# ... and one instance per further player's port (fx.pad2, ...).
grep -q 'fx-progress-agent pad$' "$ST/usr/lib/systemd/system/fx-pad@.service" \
    && grep -q 'FX_PAD_PORT=/dev/virtio-ports/%i$' "$ST/usr/lib/systemd/system/fx-pad@.service" \
    && grep -q 'fx-pad@\$attr{name}.service' "$ST/usr/lib/udev/rules.d/70-fx-progress.rules" \
    || { echo "[layer] fx-pad@.service / its udev rule missing" >&2; exit 1; }
# Same binary as systemd-suspend.service's ExecStart: the launcher pauses the VM instead.
grep -q 'fx-progress-agent sleep suspend$' "$ST/usr/lib/systemd/system/systemd-suspend.service.d/50-steamac-sleep.conf" \
    || { echo "[layer] systemd-suspend.service drop-in (fx-progress-agent sleep) missing" >&2; exit 1; }
# Reclaim Mac SSD space: path unit watches the agent's request file, oneshot runs fstrim as root.
[[ -x $ST/usr/lib/steamac/compact-disk ]] \
    && [[ -f $ST/usr/lib/systemd/system/fx-compact-disk.service \
          && -f $ST/usr/lib/systemd/system/fx-compact-disk.path ]] \
    && [[ -L $ST/usr/lib/systemd/system/multi-user.target.wants/fx-compact-disk.path ]] \
    && grep -q '^ExecStart=/usr/lib/steamac/compact-disk$' "$ST/usr/lib/systemd/system/fx-compact-disk.service" \
    && grep -q '^PathExists=/home/steamos/.local/share/steamac/compact-request$' \
        "$ST/usr/lib/systemd/system/fx-compact-disk.path" \
    || { echo "[layer] fx-compact-disk (compact-disk script / path+service / multi-user wants) missing" >&2; exit 1; }
# Give spare memory back to the Mac: same pattern, drop_caches + compact_memory as root.
[[ -x $ST/usr/lib/steamac/reclaim-memory ]] \
    && [[ -f $ST/usr/lib/systemd/system/fx-reclaim-memory.service \
          && -f $ST/usr/lib/systemd/system/fx-reclaim-memory.path ]] \
    && [[ -L $ST/usr/lib/systemd/system/multi-user.target.wants/fx-reclaim-memory.path ]] \
    && grep -q '^ExecStart=/usr/lib/steamac/reclaim-memory$' "$ST/usr/lib/systemd/system/fx-reclaim-memory.service" \
    && grep -q '^PathExists=/home/steamos/.local/share/steamac/reclaim-request$' \
        "$ST/usr/lib/systemd/system/fx-reclaim-memory.path" \
    || { echo "[layer] fx-reclaim-memory (reclaim-memory script / path+service / multi-user wants) missing" >&2; exit 1; }
# Out of memory: systemd-oomd ends the game instead of letting the VM stand still.
[[ -L $ST/usr/lib/systemd/system/multi-user.target.wants/systemd-oomd.service ]] \
    && grep -q '^SwapUsedLimit=95%$' "$ST/usr/lib/systemd/oomd.conf.d/50-steamac.conf" \
    && grep -q '^ManagedOOMSwap=kill$' "$ST/usr/lib/systemd/user/app.slice.d/50-steamac-oom.conf" \
    || { echo "[layer] systemd-oomd (multi-user wants / limit / app.slice drop-in) missing" >&2; exit 1; }

# Sanity: the pieces the initramfs and the A/B flow depend on.
for f in usr/bin/splctl usr/lib/rauc/post-install.sh usr/lib/steamac/kernelsetup.sh \
         usr/lib/steamac/rauc-shims/steamos-chroot usr/lib/steamac/steam-gfx-env \
         usr/lib/steamac/steam-shader-defaults usr/lib/steamac/steam-client usr/lib/steamac/steam-gfx-path \
         usr/lib/steamac/nested-desktop usr/lib/steamac/desktop-bin/kwin_wayland_wrapper \
         usr/lib/steamac/desktop-bin/steamosctl usr/lib/steamos/gamescope-session \
         usr/lib/steamac/compact-disk usr/lib/steamac/reclaim-memory; do
    [[ -x $ST/$f ]] || { echo "[layer] $f missing or not executable" >&2; exit 1; }
    bash -n "$ST/$f"
done
[[ -x $ST/usr/lib/steamac/steam-native-resolution && -x $ST/usr/lib/steamac/steam-idle-screensaver ]] \
    || { echo "[layer] Steam display defaults helpers missing or not executable" >&2; exit 1; }
# steam-gfx-path's helpers: DXMT games' compatibility tool and the thin DXMT tools.
[[ -x $ST/usr/lib/steamac/steam-compat-default ]] \
    || { echo "[layer] usr/lib/steamac/steam-compat-default missing or not executable" >&2; exit 1; }
[[ -x $ST/usr/lib/steamac/steam-dxmt-tool ]] \
    || { echo "[layer] usr/lib/steamac/steam-dxmt-tool missing or not executable" >&2; exit 1; }
[[ -f $ST/usr/lib/systemd/user/steam.service.d/50-steamac.conf ]] \
    || { echo "[layer] steam.service drop-in missing" >&2; exit 1; }
[[ ! -e $ST/usr/lib/systemd/user/steam.service && ! -e $ST/usr/share/deckard/RUNSTEAM.sh ]] \
    || { echo "[layer] proprietary stock Steam files must not be overlaid" >&2; exit 1; }
grep -q 'ExecStartPre=/usr/lib/steamac/steam-client' "$ST/usr/lib/systemd/user/steam.service.d/50-steamac.conf" \
    && grep -q 'ExecStartPost=/usr/lib/steamac/steam-client --watch' "$ST/usr/lib/systemd/user/steam.service.d/50-steamac.conf" \
    || { echo "[layer] steam.service client setup or watcher missing" >&2; exit 1; }
ls "$ST"/usr/lib/steamac/masks.d/*.list >/dev/null
grep -q 'ExecStartPre=-/usr/lib/steamac/steam-gfx-path' "$ST/usr/lib/systemd/user/steam.service.d/50-steamac.conf" \
    || { echo "[layer] steam-gfx-path (steam.service ExecStartPre) missing" >&2; exit 1; }
[[ -x $ST/usr/lib/steamac/stage-d3dmetal-tool.py ]] \
    && grep -Fxq 'ExecStartPre=-/usr/lib/steamac/stage-d3dmetal-tool.py --boot' "$ST/usr/lib/systemd/user/steam.service.d/50-steamac.conf" \
    || { echo "[layer] D3DMetal staging script or steam.service ExecStartPre missing" >&2; exit 1; }

# Manager drop-ins must survive staging (including the Venus merge). The
# initramfs mounts this /usr before starting PID 1; no /etc modification needed.
for manager in system user; do
    conf=usr/lib/systemd/$manager.conf.d/99-steamac-vcpu-affinity.conf
    cmp "$REPO/guest/layer/$conf" "$ST/$conf" \
        || { echo "[layer] $conf missing or overwritten" >&2; exit 1; }
done

# layer-release: content hash (excluding itself) so a boot log identifies the layer.
tree_hash=$(cd "$ST" && find usr -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
cat > "$ST/usr/lib/steamac/layer-release" <<EOF
steamac-layer content=$tree_hash rootfs-pin=$STEAMOS_BUILDID venus=$venus_info dxmt=$dxmt_info neptune=$neptune_info fossilize=$fossilize_info
EOF

# Directory/file modes come from the repo checkout; normalise and make root-owned.
find "$ST" -type d -exec chmod 0755 {} +
find "$ST" -type f -perm -u+x -exec chmod 0755 {} +
find "$ST" -type f ! -perm -u+x -exec chmod 0644 {} +

epoch=${SOURCE_DATE_EPOCH:-1767225600}
rm -f "$OUT.tmp"
mkfs.erofs -zlz4hc -T "$epoch" -U 5fea1f2a-0c6b-4d5e-9a1e-0000000000a1 --all-root -L steamac-layer "$OUT.tmp" "$ST" >/dev/null
cp "${AGENT%/*}/rustc-version" "$OUT.rustc-version"
mv "$OUT.tmp" "$OUT"
echo "[layer] $OUT: $(stat -c %s "$OUT") bytes; $(cat "$ST/usr/lib/steamac/layer-release")"
