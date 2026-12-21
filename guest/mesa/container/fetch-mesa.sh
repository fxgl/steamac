#!/bin/sh
# Runs in TOOLS_IMAGE with the source volume at /src. Leaves an exact checkout of
# $MESA_COMMIT at /src/mesa plus the venus-protocol subproject Mesa's wrap requires
# (pre-fetched so the builds can run with --wrap-mode=nodownload on a read-only tree).
# Re-uses an existing checkout when it is already at the pinned commits.
set -eu
: "${MESA_URL:?}" "${MESA_COMMIT:?}" "${VENUS_PROTOCOL_URL:?}" "${VENUS_PROTOCOL_COMMIT:?}"
apk add --no-cache -q git ca-certificates >/dev/null

# fetch_commit <dir> <url> <commit>
fetch_commit() {
    rm -rf "$1"
    git init -q "$1"
    git -C "$1" remote add origin "$2"
    n=0
    until git -C "$1" fetch -q --depth 1 origin "$3"; do
        n=$((n + 1)); [ "$n" -ge 5 ] && { echo "fetch of $2 $3 failed" >&2; exit 1; }
        sleep 5
    done
    git -C "$1" -c advice.detachedHead=false checkout -q FETCH_HEAD
    test "$(git -C "$1" rev-parse HEAD)" = "$3"
}

# at_commit <dir> <commit>
at_commit() {
    [ -d "$1/.git" ] && [ "$(git -C "$1" rev-parse HEAD 2>/dev/null)" = "$2" ] \
        && [ -z "$(git -C "$1" status --porcelain --untracked-files=no)" ]
}

if at_commit /src/mesa "$MESA_COMMIT"; then
    echo "mesa source already at $MESA_COMMIT"
else
    fetch_commit /src/mesa "$MESA_URL" "$MESA_COMMIT"
    echo "mesa: $(git -C /src/mesa log -1 --format='%H %s')"
fi

# The wrap names the directory and tag; we pin the tag's commit.
wrap=/src/mesa/subprojects/venus-protocol.wrap
vp_dir=/src/mesa/subprojects/$(sed -n 's/^directory *= *//p' "$wrap")
vp_rev=$(sed -n 's/^revision *= *//p' "$wrap")
if at_commit "$vp_dir" "$VENUS_PROTOCOL_COMMIT"; then
    echo "venus-protocol already at $VENUS_PROTOCOL_COMMIT"
else
    fetch_commit "$vp_dir" "$VENUS_PROTOCOL_URL" "$VENUS_PROTOCOL_COMMIT"
    echo "venus-protocol ($vp_rev): $(git -C "$vp_dir" log -1 --format='%H %s')"
fi

# Cache the verified archive before publishing it to the read-only build mounts.
fetch_archive() (
    url=$1 archive=$2 hash=$3
    if [ -f "$archive" ] && printf '%s  %s\n' "$hash" "$archive" | sha256sum -cs -; then
        return
    fi
    tmp=$(mktemp "$archive.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    wget -q -O "$tmp" "$url"
    printf '%s  %s\n' "$hash" "$tmp" | sha256sum -c -
    mv "$tmp" "$archive"
)

# The Deckard image supplies Meson 1.4. Mesa now requires at least 1.5.
fetch_archive https://files.pythonhosted.org/packages/source/m/meson/meson-1.8.2.tar.gz \
    /src/meson.tar.gz c105816d8158c76b72adcb9ff60297719096da7d07f6b1f000fd8c013cd387af

# Wayland 1.23's scanner rejects the new color-management XML in strict mode.
fetch_archive https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.26.0/downloads/wayland-1.26.0.tar.xz \
    /src/wayland.tar.xz 64176eaa46e4969903e286f8e5ef8331affc17fdf03ac9b58381d2b23162b7a3

# Preload Mesa's Wayland XML wrap when the SteamOS toolchain lacks version 1.49.
wrap=/src/mesa/subprojects/wayland-protocols.wrap
url=$(sed -n 's/^source_url *= *//p' "$wrap")
name=$(sed -n 's/^source_filename *= *//p' "$wrap")
hash=$(sed -n 's/^source_hash *= *//p' "$wrap")
: "${url:?}" "${name:?}" "${hash:?}"
cache=/src/mesa/subprojects/packagecache
mkdir -p "$cache"
fetch_archive "$url" "$cache/$name" "$hash"
