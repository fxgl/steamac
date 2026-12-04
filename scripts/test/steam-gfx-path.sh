#!/bin/bash
# SPDX-License-Identifier: MIT
# guest/layer/usr/lib/steamac/steam-gfx-path against a fake Steam tree (two x86-64 Protons, an ARM64 Proton, prefixes)
# and a DXMT payload, with stand-ins for steam-dxmt-tool and steam-compat-default. Layers before the thin DXMT tools
# swapped DXMT into x86-64 Protons in place; legacy() recreates what they left. Every boot undoes it:
#   helpers   the thin tools are built only on a DXMT boot, after the restore; steam-compat-default gets the mode
#             (vulkan without DXMT files)
#   restore   Proton's files are back byte for byte, every added file and marker is gone, prefixes hold Proton's
#             DXVK again and nothing else changed, on a DXMT boot as on a Vulkan one; a second run changes nothing
#   update    Steam updated a Proton after the swap: its new stock files stay, the stale originals go
#   d3d12     a payload's d3d12.dll in place of vkd3d-proton's goes back too
#   poisoned  a kept original that is a DXMT file (kept by an older script) is never restored: the file stays, a log
#             line points at Steam's Verify integrity, the backup goes
#   foreign   DXMT files of a payload this layer does not carry, with no checksums kept: still recognised, Proton's
#             kept originals go back
#   noorig    a DXMT file with no kept original and no stock copy: it stays, a WARNING names Steam's Verify integrity,
#             no "DXVK back"
#   oldlayer  an older layer dropped $STATE/orig and left DXMT files: Proton's files come back from $STATE/stock; a
#             Proton update makes the stock copy stale (never restored)
#   thin      a marked prefix that moved to a thin DXMT tool keeps the tool's winemetal.dll entry
# usage: scripts/test/steam-gfx-path.sh
set -u
S=$(cd "$(dirname "$0")/../.." && pwd)/guest/layer/usr/lib/steamac/steam-gfx-path
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; fail() { fails=$((fails + 1)); echo "FAIL [$1]: $2"; }
blob() { head -c 300 /dev/zero | tr '\0' "$2" > "$1"; }
# a DXMT build's PE file carries the dxmt:: symbols
dxblob() { { printf '_ZN4dxmt6Logger10s_instanceE'; head -c 270 /dev/zero | tr '\0' "$2"; } > "$1"; }
ST=$T/steam; P1="$ST/steamapps/common/Proton 10.0"; P2=$ST/compatibilitytools.d/Proton-custom
D1=$P1/files/lib/wine/dxvk/x86_64-windows; D2=$P2/files/lib/wine/dxvk/x86_64-windows
stock_protons() {
  local p f
  for p in "$P1" "$P2"; do
    mkdir -p "$p/files/lib/wine/dxvk/x86_64-windows" "$p/files/lib/wine/x86_64-windows" "$p/files/lib/wine/x86_64-unix"
    for f in d3d11 dxgi d3d10core d3d9; do blob "$p/files/lib/wine/dxvk/x86_64-windows/$f.dll" v; done
    blob "$p/files/lib/wine/x86_64-windows/d3d11.dll" w; echo 1 > "$p/version"
    mkdir -p "$p/files/share/default_pfx/drive_c/windows/system32"
    ln -sfn ../../../../../lib/wine/x86_64-windows/d3d11.dll "$p/files/share/default_pfx/drive_c/windows/system32/d3d11.dll"
  done
  mkdir -p "$P1/files/lib/wine/vkd3d-proton/x86_64-windows"
  for f in d3d12 d3d12core; do blob "$P1/files/lib/wine/vkd3d-proton/x86_64-windows/$f.dll" r; done
}
stock_protons
# an ARM64 Proton: DXVK/vkd3d-proton sets, but no x86-64 Wine; it stays stock
P3=$ST/steamapps/common/Proton-arm64
mkdir -p "$P3/files/lib/wine/dxvk/x86_64-windows" "$P3/files/lib/wine/vkd3d-proton/x86_64-windows"
for f in d3d11 dxgi d3d10core; do blob "$P3/files/lib/wine/dxvk/x86_64-windows/$f.dll" a; done
blob "$P3/files/lib/wine/vkd3d-proton/x86_64-windows/d3d12.dll" a
prefixes() {
  local a s f
  for a in 100 200; do
    s=$ST/steamapps/compatdata/$a/pfx/drive_c/windows/system32; mkdir -p "$s"
    for f in d3d11 dxgi d3d10core; do cp "$D1/$f.dll" "$s/"; done; blob "$s/kernel32.dll" k
  done
}
prefixes
X=$T/dxmt; mkdir -p "$X/x86_64-windows" "$X/x86_64-unix"
for f in d3d11 dxgi d3d10core winemetal; do blob "$X/x86_64-windows/$f.dll" m; done; blob "$X/x86_64-unix/winemetal.so" s
for h in tool compat; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\n' "$h" > "$T/$h"; chmod +x "$T/$h"; done
snap() { (cd "$T" && find steam -type f | LC_ALL=C sort | while read -r f; do echo "$f $(cksum < "$f")"; done
  find steam -type l | LC_ALL=C sort | while read -r f; do echo "$f -> $(readlink "$f")"; done); }
run() { echo "$1" > "$T/cmdline"; : > "$T/calls"
  STEAMAC_CMDLINE=$T/cmdline STEAMAC_STEAM_ROOT=$ST STEAMAC_DXMT_DIR=${2:-$X} STEAMAC_GFX_STATE=$T/state HOME=$T \
    STEAMAC_DXMT_TOOL=$T/tool STEAMAC_COMPAT_DEFAULT=$T/compat CALLS=$T/calls bash "$S" 2>>"$T/log"; }
key() { printf '%s' "$1" | cksum | cut -d' ' -f1; }
# What an older layer's in-place swap left: DXMT's files (builtin marker cleared) in the Proton's tree, Proton's
# originals and the installed checksums in $STATE/orig, winemetal next to Wine's builtins and in the prefix template,
# a placeholder in each prefix.
legacy() { # proton, payload
  local p=$1 W=$1/files/lib/wine B; B=$T/state/orig/$(key "$1"); local d f D
  mkdir -p "$B"
  for d in dxvk/d3d11 dxvk/dxgi dxvk/d3d10core vkd3d-proton/d3d12; do
    f=${d#*/}; D=$W/${d%/*}/x86_64-windows
    [[ -f $D/$f.dll && -f $2/x86_64-windows/$f.dll ]] || continue
    cp "$D/$f.dll" "$B/$f.dll"
    cp "$2/x86_64-windows/$f.dll" "$D/$f.dll"; dd if=/dev/zero of="$D/$f.dll" bs=1 seek=64 count=16 conv=notrunc status=none
    cksum < "$D/$f.dll" | cut -d' ' -f1 >> "$B/installed"
  done
  cp "$2/x86_64-windows/winemetal.dll" "$W/x86_64-windows/winemetal.dll"
  cp "$2/x86_64-unix/winemetal.so" "$W/x86_64-unix/winemetal.so"
  ln -sfn ../../../../../lib/wine/x86_64-windows/winemetal.dll "$p/files/share/default_pfx/drive_c/windows/system32/winemetal.dll"
  printf '%s\n' "$p" > "$B/path"; cksum < "$p/version" | cut -d' ' -f1 > "$B/version"; touch "$W/.steamac-dxmt"
  for d in "$ST"/steamapps/compatdata/*/pfx; do
    cp "$2/x86_64-windows/winemetal.dll" "$d/drive_c/windows/system32/winemetal.dll"; touch "$d/.steamac-dxmt"
    # a game start: Proton copied its (DXMT) set into the prefix
    for f in d3d11 dxgi d3d10core; do cp "$W/dxvk/x86_64-windows/$f.dll" "$d/drive_c/windows/system32/"; done
  done
}
clean() { # what every restore must leave: label
  local a s f
  for a in 100 200; do
    s=$ST/steamapps/compatdata/$a/pfx
    [ ! -e "$s/drive_c/windows/system32/winemetal.dll" ] && [ ! -e "$s/.steamac-dxmt" ] || fail "$1" "prefix $a residue"
    for f in d3d11 dxgi d3d10core; do grep -q m "$s/drive_c/windows/system32/$f.dll" && fail "$1" "prefix $a $f.dll still DXMT"; done
  done
  [ -z "$(ls -A "$T/state/orig" 2>/dev/null)" ] || fail "$1" "backups left in state"
}

# helpers: the restore runs first, the thin tools are built only on a DXMT boot
stock=$(snap)
run "quiet steamac.gfx=dxmt"
[ "$(cat "$T/calls")" = "$(printf 'tool \ncompat dxmt')" ] || fail helpers "DXMT boot: $(tr '\n' '|' < "$T/calls")"
[ "$(snap)" = "$stock" ] || fail helpers "a stock tree changed"
run "steamac.gfx=vulkan"; [ "$(cat "$T/calls")" = "compat vulkan" ] || fail helpers "Vulkan boot: $(tr '\n' '|' < "$T/calls")"
run "steamac.gfx=dxmt" "$T/none"; [ "$(cat "$T/calls")" = "compat vulkan" ] || fail helpers "no payload: $(tr '\n' '|' < "$T/calls")"

# restore, on both boots
for mode in dxmt vulkan; do
  legacy "$P1" "$X"; legacy "$P2" "$X"
  run "steamac.gfx=$mode"
  got=$(snap | grep -v "/compatdata/")
  [ "$got" = "$(echo "$stock" | grep -v "/compatdata/")" ] \
    || fail restore "$mode: Proton trees differ from stock: $(diff <(echo "$stock" | grep -v /compatdata/) <(echo "$got") | head -4 | tr '\n' '|')"
  clean "restore $mode"
  grep -q "DXVK back in $P1" "$T/log" || fail restore "$mode: no log line"
  s2=$(snap); run "steamac.gfx=$mode"; [ "$(snap)" = "$s2" ] || fail restore "$mode: second run changed files"
  for f in dxvk/x86_64-windows/d3d11 vkd3d-proton/x86_64-windows/d3d12; do
    [ "$(tr -d a < "$P3/files/lib/wine/$f.dll")" = "" ] || fail arm64 "ARM64 Proton $f.dll touched"; done
done

# update: Steam put new stock files (u) and a new version into P1 after the swap
legacy "$P1" "$X"
for f in d3d11 dxgi d3d10core d3d9; do blob "$D1/$f.dll" u; done; echo 2 > "$P1/version"
run "steamac.gfx=vulkan"
for f in d3d11 dxgi d3d10core; do [ "$(tr -d u < "$D1/$f.dll")" = "" ] || fail update "$f.dll is not the updated stock file"; done
[ ! -e "$P1/files/lib/wine/x86_64-windows/winemetal.dll" ] && [ ! -e "$P1/files/lib/wine/.steamac-dxmt" ] \
  || fail update "residue after the update"
clean update

# d3d12: a payload that had DXMT's d3d12.dll
stock_protons; rm -rf "$T/state"
blob "$X/x86_64-windows/d3d12.dll" m; legacy "$P1" "$X"; rm -f "$X/x86_64-windows/d3d12.dll"
grep -q m "$P1/files/lib/wine/vkd3d-proton/x86_64-windows/d3d12.dll" || fail d3d12 "fixture: no DXMT d3d12.dll"
run "steamac.gfx=dxmt"
[ "$(tr -d r < "$P1/files/lib/wine/vkd3d-proton/x86_64-windows/d3d12.dll")" = "" ] || fail d3d12 "vkd3d-proton's d3d12.dll not back"
clean d3d12

# poisoned: a kept original that is DXMT's, and no stock copy
stock_protons; rm -rf "$T/state"; legacy "$P2" "$X"
B2=$T/state/orig/$(key "$P2")
dxblob "$B2/d3d11.dll" z
cp "$D2/d3d11.dll" "$T/ours.dll"; : > "$T/log"
run "steamac.gfx=vulkan"
cmp -s "$D2/d3d11.dll" "$B2/d3d11.dll" 2>/dev/null && fail poisoned "poisoned backup restored"
grep -qF "d3d11.dll of $P2 is DXMT's" "$T/log" && grep -q "Verify integrity" "$T/log" || fail poisoned "no log line: $(cat "$T/log")"
cmp -s "$D2/d3d11.dll" "$T/ours.dll" || fail poisoned "d3d11.dll changed although nothing sound was kept"
cmp -s "$D2/dxgi.dll" "$D2/d3d9.dll" || fail poisoned "sound kept original of dxgi.dll not restored"
[ -z "$(ls -A "$T/state/orig" 2>/dev/null)" ] || fail poisoned "poisoned backup left in state"

# foreign: another layer's payload (dxmt:: symbols), checksums lost
stock_protons; rm -rf "$T/state"; : > "$T/log"
DA=$T/dxa; mkdir -p "$DA/x86_64-windows" "$DA/x86_64-unix"
for f in d3d11 dxgi d3d10core winemetal; do dxblob "$DA/x86_64-windows/$f.dll" a; done; blob "$DA/x86_64-unix/winemetal.so" s
legacy "$P1" "$DA"; rm -f "$T"/state/orig/*/installed
run "steamac.gfx=dxmt"
for f in d3d11 dxgi d3d10core; do cmp -s "$D1/$f.dll" "$D1/d3d9.dll" || fail foreign "$f.dll not Proton's"; done
clean foreign

# noorig: DXMT's dxgi.dll in Proton's tree with nothing kept
stock_protons; rm -rf "$T/state"; legacy "$P1" "$DA"; rm -f "$T"/state/orig/*/dxgi.dll; : > "$T/log"
run "steamac.gfx=vulkan"
cmp -s "$D1/d3d11.dll" "$D1/d3d9.dll" || fail noorig "kept d3d11.dll not restored"
grep -q dxmt "$D1/dxgi.dll" || fail noorig "dxgi.dll changed although no original was kept"
grep -q "WARNING: no original of dxgi.dll kept for $P1.*Verify integrity" "$T/log" || fail noorig "no warning: $(cat "$T/log")"
grep -q "DXVK back in $P1" "$T/log" && fail noorig "claims DXVK back with DXMT's dxgi.dll in place"

# oldlayer: a stock run keeps the stock copies; an older layer then swapped DXMT in and dropped $STATE/orig
stock_protons; rm -rf "$T/state"; run "steamac.gfx=vulkan"
legacy "$P1" "$DA"; rm -rf "$T/state/orig"; rm -f "$P1/files/lib/wine/.steamac-dxmt"; : > "$T/log"
run "steamac.gfx=dxmt"
for f in d3d11 dxgi d3d10core; do cmp -s "$D1/$f.dll" "$D1/d3d9.dll" || fail oldlayer "$f.dll not restored from the stock copy"; done
grep -q "WARNING" "$T/log" && fail oldlayer "warning although a stock copy existed: $(grep WARNING "$T/log" | head -1)"
# stale stock copy: Proton updated after the copy was made
legacy "$P1" "$DA"; rm -rf "$T/state/orig"; echo 9 > "$P1/version"; : > "$T/log"
run "steamac.gfx=vulkan"
grep -q dxmt "$D1/dxgi.dll" || fail oldlayer "stale stock copy (older Proton version) restored"
grep -q "WARNING: no original of" "$T/log" || fail oldlayer "no warning for a stale stock copy"

# thin: a marked prefix whose game now runs on a thin DXMT tool keeps that tool's winemetal.dll entry
N=$ST/steamapps/compatdata/300
mkdir -p "$N/pfx/drive_c/windows/system32"
printf '%s\n' "$ST/compatibilitytools.d/steamac-dxmt-x86-64/tool/files/lib/" > "$N/config_info"
printf 'thin tool winemetal' > "$N/pfx/drive_c/windows/system32/winemetal.dll"; touch "$N/pfx/.steamac-dxmt"
thin_sum=$(cksum < "$N/pfx/drive_c/windows/system32/winemetal.dll")
run "steamac.gfx=dxmt"
[ "$(cksum < "$N/pfx/drive_c/windows/system32/winemetal.dll")" = "$thin_sum" ] || fail thin "the thin tool's winemetal.dll entry removed"
[ ! -e "$N/pfx/.steamac-dxmt" ] || fail thin "mark left"
echo "steam-gfx-path: $([ $fails = 0 ] && echo passed || echo FAILED)"
exit $((fails > 0))
