#!/usr/bin/env bash
# Assemble work/out/FX Steam Launcher.app (called by build.sh with the freshly built binary):
#   Contents/MacOS/steamac-vm           launcher, rpath @executable_path/../Frameworks only
#   Contents/Frameworks/*.dylib         libkrun, libvirglrenderer, libMoltenVK, libvulkan_kosmickrisp
#                                       (when built: host/kosmickrisp, macOS 26+), libwmtr_host
#                                       (when built: host/dxmt), libsteamac_shader_store (the
#                                       shader store, host/shader-store; dlopened by the launcher),
#                                       the Intel libd3dmetal-native adapter for Neptune,
#                                       + their non-system dependencies (libepoxy), install names
#                                       @rpath/<name>; libsteamac_voucher_guard (build.sh)
#   Contents/Frameworks/Sparkle.framework  in-app updates (SparkleUpdates), build.sh's copy of
#                                       SwiftPM's; without the XPC services (sandboxed apps only)
#                                       and headers
#   Contents/Resources/                 gvproxy, Image, initramfs.cpio.gz, steamac-layer.img,
#                                       Intel virgl_render_server (Neptune; loads a user-supplied
#                                       Apple D3DMetal framework at runtime),
#                                       desync + steamdeck-images.pem (Valve RAUC CA) for
#                                       "Create New Disk…", generated licenses/ notices,
#                                       Assets.car + AppIcon.icns (app icon, see below),
#                                       <lang>.lproj (string catalogs compiled by build.sh)
# The SteamOS disk is not bundled (Settings > Advanced "Disk image" / "Create New Disk…"). Signed
# with the hypervisor + disable-library-validation entitlements, with the Developer ID certificate
# if the keychain has one (sign-identity.sh), else ad hoc. Built in a temp dir, then moved in place.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT="$ROOT/work/out"
KRUN_PREFIX="${KRUN_PREFIX:-$OUT/host}"
BIN="${1:?usage: bundle.sh <steamac-vm binary>}"
NAME="FX Steam Launcher"
APP="$OUT/$NAME.app"
STAGE="$OUT/.bundle.$$"
TMP="$STAGE/$NAME.app"
WORKER="$KRUN_PREFIX/libexec/virgl_render_server"
ADAPTER="$KRUN_PREFIX/lib/libd3dmetal-native.dylib"

die() { echo "bundle.sh: $*" >&2; exit 1; }

# Fail before notices/staging (and before touching an existing app).
python3 "$ROOT/scripts/guest-artifacts.py" check-release
for f in Image initramfs.cpio.gz steamac-layer.img host/bin/gvproxy host/bin/desync Frameworks/Sparkle.framework/Sparkle \
         Frameworks/libsteamac_voucher_guard.dylib; do
    [[ -f "$OUT/$f" ]] || die "missing $OUT/$f"
done
[[ -f "$WORKER" && -x "$WORKER" ]] || die "missing render worker: $WORKER (run host/virglrenderer/build.sh --neptune)"
[[ -f "$ADAPTER" ]] || die "missing D3DMetal adapter: $ADAPTER (run host/virglrenderer/build-neptune-d3dmetal.sh)"

rm -rf "$STAGE"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$TMP/Contents/MacOS" "$TMP/Contents/Frameworks" "$TMP/Contents/Resources"

# build.sh's Info.plist carries the build identity crash reports use (SteamacGitCommit, ...).
PLIST="$HERE/.build/Info.plist"
[[ -f $PLIST ]] || PLIST="$HERE/Info.plist"
cp "$PLIST" "$TMP/Contents/Info.plist"
# Lets the app find the repo's work/out/steamos.img as its default disk when moved elsewhere.
/usr/libexec/PlistBuddy -c "Add :SteamacBuildOut string $OUT" "$TMP/Contents/Info.plist"
# Release defaults (AppBundle.releaseDefaults): SSH off, generated guest password, no default
# password on created disks. The dev launcher work/out/steamac-vm (embedded Info.plist) has none.
/usr/libexec/PlistBuddy -c "Add :SteamacReleaseDefaults bool true" "$TMP/Contents/Info.plist"
printf 'APPL????' > "$TMP/Contents/PkgInfo"

exe="$TMP/Contents/MacOS/steamac-vm"
cp "$BIN" "$exe"
chmod u+w "$exe"

is_system() { [[ "$1" == /usr/lib/* || "$1" == /System/* ]]; }

# Copy a dylib (and, recursively, its non-system dependencies) into Frameworks.
FW="$TMP/Contents/Frameworks"
copy_lib() {
    local src="$1" name
    name=$(basename "$src")
    [[ -f "$FW/$name" ]] && return 0
    cp -L "$src" "$FW/$name"
    chmod u+w "$FW/$name"
    install_name_tool -id "@rpath/$name" "$FW/$name" 2>/dev/null
    local dep
    while read -r dep; do
        is_system "$dep" && continue
        local base
        base=$(basename "$dep")
        if [[ "$dep" == @rpath/* ]]; then
            [[ "$base" == "$name" ]] && continue
            [[ -f "$KRUN_PREFIX/lib/$base" ]] || { echo "bundle.sh: $name needs $dep, not in $KRUN_PREFIX/lib" >&2; exit 1; }
            copy_lib "$KRUN_PREFIX/lib/$base"
        else
            [[ -f "$dep" ]] || { echo "bundle.sh: $name needs $dep (not found)" >&2; exit 1; }
            install_name_tool -change "$dep" "@rpath/$base" "$FW/$name" 2>/dev/null
            copy_lib "$dep"
        fi
    done < <(otool -L "$FW/$name" | awk 'NR > 1 {print $1}')
    # Dependencies resolve next to each other. otool -l prints an LC_RPATH entry as
    # "path @loader_path (offset 12)"; adding an existing one is an error.
    if ! otool -l "$FW/$name" | awk '$1 == "path" && $2 == "@loader_path" { found = 1 } END { exit !found }'; then
        install_name_tool -add_rpath @loader_path "$FW/$name"
    fi
}

# virglrenderer opens the Vulkan driver at runtime (@rpath, Settings > Advanced "Vulkan driver"):
# MoltenVK always, KosmicKrisp when it was built (macOS 26+ build hosts).
libs=(libkrun.2.dylib libvirglrenderer.1.dylib libMoltenVK.dylib)
[[ -f "$KRUN_PREFIX/lib/libvulkan_kosmickrisp.dylib" ]] && libs+=(libvulkan_kosmickrisp.dylib)
[[ -f "$KRUN_PREFIX/lib/libwmtr_host.dylib" ]] && libs+=(libwmtr_host.dylib)
[[ -f "$KRUN_PREFIX/lib/libsteamac_shader_store.dylib" ]] && libs+=(libsteamac_shader_store.dylib)
for lib in "${libs[@]}"; do
    copy_lib "$KRUN_PREFIX/lib/$lib"
done

# These Intel binaries do not link each other, our ARM64 libraries, or the user's
# GPTK. Keep their load commands as built; don't follow dependencies into the app.
worker="$TMP/Contents/Resources/virgl_render_server"
adapter="$FW/libd3dmetal-native.dylib"
install -m 755 "$WORKER" "$worker"
install -m 755 "$ADAPTER" "$adapter"
[[ $(otool -D "$adapter" | sed -n '2p') == @rpath/libd3dmetal-native.dylib ]] \
    || die "unexpected install name for $ADAPTER"
for f in "$worker" "$adapter"; do
    [[ $(lipo -archs "$f") == x86_64 ]] || die "$(basename "$f"): expected an x86_64 Mach-O"
    kind=$(otool -hv "$f" | awk 'NR == 4 {print $5}')
    if [[ "$f" == "$worker" ]]; then
        [[ "$kind" == EXECUTE ]] || die "virgl_render_server is not a Mach-O executable"
        first_dep=2
    else
        [[ "$kind" == DYLIB ]] || die "libd3dmetal-native is not a Mach-O dylib"
        first_dep=3 # LC_ID_DYLIB is reported before its dependencies.
    fi
    linked=$(otool -L "$f")
    while read -r dep; do
        is_system "$dep" || die "$(basename "$f"): unexpected dependency $dep"
    done < <(awk -v first="$first_dep" 'NR >= first {print $1}' <<<"$linked")
done
ditto "$OUT/Frameworks/Sparkle.framework" "$FW/Sparkle.framework"
install -m 755 "$OUT/Frameworks/libsteamac_voucher_guard.dylib" "$FW/"
rm -rf "$FW/Sparkle.framework/Versions/B/"{XPCServices,Headers,PrivateHeaders,Modules} \
       "$FW/Sparkle.framework/"{XPCServices,Headers,PrivateHeaders,Modules}

# The executable: only the bundle's Frameworks on its rpath.
while read -r rp; do
    install_name_tool -delete_rpath "$rp" "$exe" 2>/dev/null   # (re-signed below)
done < <(otool -l "$exe" | awk '/cmd LC_RPATH/ {getline; getline; print $2}')
install_name_tool -add_rpath @executable_path/../Frameworks "$exe" 2>/dev/null
while read -r dep; do
    is_system "$dep" && continue
    [[ "$dep" == @rpath/* ]] || { echo "bundle.sh: steamac-vm links $dep" >&2; exit 1; }
    [[ -e "$FW/${dep#@rpath/}" ]] || { echo "bundle.sh: $dep not bundled" >&2; exit 1; }
done < <(otool -L "$exe" | awk 'NR > 1 {print $1}')

# Resources (APFS clones where possible; the layer and kernel are rebuilt by the guest scripts).
for f in Image initramfs.cpio.gz steamac-layer.img; do
    cp -c "$OUT/$f" "$TMP/Contents/Resources/$f" 2>/dev/null || cp "$OUT/$f" "$TMP/Contents/Resources/$f"
done
for f in initramfs.cpio.gz.busybox-version initramfs.cpio.gz.busybox-copyright steamac-layer.img.rustc-version; do
    cp "$OUT/$f" "$TMP/Contents/Resources/$f"
done
cp "$OUT/host/bin/gvproxy" "$TMP/Contents/Resources/gvproxy"
cp "$OUT/host/bin/desync" "$TMP/Contents/Resources/desync"
chmod 755 "$TMP/Contents/Resources/gvproxy" "$TMP/Contents/Resources/desync"
cp "$ROOT/scripts/keys/steamdeck-images.pem" "$TMP/Contents/Resources/steamdeck-images.pem"
cp "$HERE/ShortcutBadge.png" "$TMP/Contents/Resources/"
for lproj in "$HERE/.build/l10n"/*.lproj; do
    [[ -d $lproj ]] || { echo "bundle.sh: no compiled localizations in $HERE/.build/l10n (run build.sh)" >&2; exit 1; }
    cp -R "$lproj" "$TMP/Contents/Resources/"
done

# App icon: AppIcon.icon (Icon Composer document) compiled by Xcode 26's actool into Assets.car
# (layered Liquid Glass icon for macOS 26, pre-rendered squircle renditions for macOS 15) and an
# AppIcon.icns fallback; Info.plist names them (CFBundleIconName / CFBundleIconFile = AppIcon).
if ! log=$(xcrun actool "$HERE/AppIcon.icon" --compile "$TMP/Contents/Resources" --platform macosx \
        --minimum-deployment-target 15.0 --app-icon AppIcon \
        --output-partial-info-plist "$STAGE/icon-info.plist" 2>&1) \
        || [[ ! -f "$TMP/Contents/Resources/Assets.car" || ! -f "$TMP/Contents/Resources/AppIcon.icns" ]]; then
    echo "$log" >&2
    echo "bundle.sh: actool did not compile $HERE/AppIcon.icon (needs Xcode 26 or newer)" >&2
    exit 1
fi
rm -f "$STAGE/icon-info.plist"

# Newer build hosts must not silently raise the bundle's minimum macOS version.
# KosmicKrisp is the only exception: Settings gates its runtime dlopen on macOS 26+.
python3 - "$TMP" <<'PY'
from pathlib import Path
import plistlib
import re
import subprocess
import sys

app = Path(sys.argv[1])
with (app / 'Contents/Info.plist').open('rb') as f:
    minimum = plistlib.load(f)['LSMinimumSystemVersion']

def version(text):
    parts = tuple(int(p) for p in text.split('.'))
    return parts + (0,) * (3 - len(parts))

magic = {b'\xfe\xed\xfa\xce', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xcf\xfa\xed\xfe',
         b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca', b'\xca\xfe\xba\xbf', b'\xbf\xba\xfe\xca'}
failures = []
for directory in ('MacOS', 'Frameworks', 'Resources'):
    for path in sorted((app / 'Contents' / directory).rglob('*')):
        if not path.is_file():
            continue
        with path.open('rb') as f:
            if f.read(4) not in magic:
                continue
        limit = '26.0' if path == app / 'Contents/Frameworks/libvulkan_kosmickrisp.dylib' else minimum
        result = subprocess.run(['xcrun', 'vtool', '-show-build', str(path)],
                                capture_output=True, text=True)
        minos = re.findall(r'^\s*minos\s+([0-9.]+)\s*$', result.stdout, re.M)
        relative = path.relative_to(app)
        if result.returncode or not minos:
            failures.append(f'{relative}: cannot read LC_BUILD_VERSION minos: {result.stderr.strip()}')
        elif any(version(v) > version(limit) for v in minos):
            failures.append(f'{relative}: LC_BUILD_VERSION minos {", ".join(minos)} exceeds macOS {limit}')
if failures:
    sys.exit('bundle.sh: deployment target check failed:\n  ' + '\n  '.join(failures))
print(f'bundle.sh: Mach-O deployment targets <= macOS {minimum} (KosmicKrisp <= 26.0)')
PY

# Recheck the originals, the copied receipts and the copied bytes before sealing the app. A concurrent
# rebuild during assembly must not publish mismatched parts.
python3 "$ROOT/scripts/guest-artifacts.py" check-release
python3 "$ROOT/scripts/guest-artifacts.py" copy-receipts "$TMP/Contents/Resources"
python3 "$ROOT/scripts/guest-artifacts.py" check-bundle "$TMP/Contents/Resources"
# Read the verified copy, not a possibly newer guest build in work/out.
"$HERE/licenses.sh" "$TMP/Contents/Resources"
[[ -s "$TMP/Contents/Resources/licenses/THIRD-PARTY-NOTICES.txt" ]] || { echo 'bundle.sh: missing notices index' >&2; exit 1; }

# Sign inside-out: libraries, helper executables, Sparkle's helpers and framework, then the bundle
# (executable + sealed resources). The worker has no extra entitlements. Only the app itself needs an
# identity that outlives a rebuild.
for f in "$FW"/*.dylib "$worker" "$TMP/Contents/Resources/gvproxy" "$TMP/Contents/Resources/desync" \
         "$FW/Sparkle.framework/Versions/B/Autoupdate" "$FW/Sparkle.framework/Versions/B/Updater.app" "$FW/Sparkle.framework"; do
    codesign --force --sign - --timestamp=none "$f"
done
codesign --force --sign "$("$HERE/sign-identity.sh" --local)" --timestamp=none --entitlements "$HERE/steamac-vm.entitlements" "$TMP"
codesign --verify --deep --strict "$TMP"

rm -rf "$APP"
mv "$TMP" "$APP"
rmdir "$STAGE"
trap - EXIT
echo "built $APP"
