# Sourced by build.sh. The default macOS toolchain is also used by DXMT.
LLVM_MINGW_VERSION=20260908
LLVM_MINGW_SHA256=d1dc5d1ecf3a3ced5ed5544c72f1acd0c8e84eb3024d520ecc6b143eec62a149

llvm_mingw() (
    set -e
    if [[ -n ${LLVM_MINGW:-} ]]; then
        cd "$LLVM_MINGW" && pwd
        exit
    fi

    local name="llvm-mingw-$LLVM_MINGW_VERSION-ucrt-macos-universal"
    local cache="$root/work/cache/toolchains"
    local prefix="$cache/$name" archive="$root/work/cache/dxmt/$name.tar.xz" legacy
    legacy=$(cat "$cache/.pin" 2>/dev/null || :) # DXMT recorded Wine and LLVM-MinGW on one line.
    if [[ -x "$prefix/bin/x86_64-w64-mingw32-clang" && -x "$prefix/bin/ld.lld" ]] &&
        { [[ $(cat "$prefix/.sha256" 2>/dev/null) == "$LLVM_MINGW_SHA256" ]] ||
          [[ ${legacy#* } == "$LLVM_MINGW_SHA256" ]]; }; then
        printf '%s\n' "$prefix"
        exit 0
    fi

    echo ">> Neptune: installing $name" >&2
    mkdir -p "$cache" "$(dirname "$archive")"
    local stage source
    stage=$(mktemp -d "$cache/.llvm-mingw.XXXXXXXX")
    trap 'rm -rf "$stage"' EXIT
    source=$archive
    if [[ ! -f $archive ]]; then
        source="$stage/$name.tar.xz"
        curl -fsSL --retry 3 -o "$source" \
            "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$name.tar.xz"
    fi
    if ! printf '%s  %s\n' "$LLVM_MINGW_SHA256" "$source" | shasum -a 256 -c - >&2; then
        echo "LLVM-MinGW archive checksum mismatch; remove $archive if it was cached" >&2
        exit 1
    fi
    if [[ $source != "$archive" ]]; then
        mv -f "$source" "$archive"
    fi
    tar -xf "$archive" -C "$stage"
    printf '%s\n' "$LLVM_MINGW_SHA256" > "$stage/$name/.sha256"
    rm -rf "$prefix"
    mv "$stage/$name" "$prefix"
    printf '%s\n' "$prefix"
)

aarch64_sysroot() (
    set -e
    if [[ -n ${STEAMAC_AARCH64_SYSROOT:-} ]]; then
        cd "$STEAMAC_AARCH64_SYSROOT" && pwd
        exit
    fi

    . "$root/scripts/config.env"
    local cache="$root/work/cache/toolchains" key sysroot stage
    key=$(
        cd "$root"
        {
            printf '%s\n' "$BUILDER_IMAGE" "$BUILDER_BASE" "$DEBIAN_SNAPSHOT"
            shasum -a 256 docker/steamac.disk-builder.Dockerfile guest/neptune/export-sysroot.sh
        } | shasum -a 256 | cut -d ' ' -f 1
    )
    sysroot="$cache/debian-$DEBIAN_SNAPSHOT-arm64-${key:0:16}"
    if [[ ! -d $sysroot ]]; then
        echo ">> Neptune: preparing Debian ARM64 sysroot ($DEBIAN_SNAPSHOT)" >&2
        docker image inspect "$BUILDER_IMAGE" >/dev/null 2>&1 || "$root/scripts/build-image.sh" builder >&2
        mkdir -p "$cache"
        stage=$(mktemp -d "$cache/.neptune-sysroot.XXXXXXXX")
        trap 'rm -rf "$stage"' EXIT
        docker run --rm --platform linux/arm64 \
            -e DEBIAN_SNAPSHOT="$DEBIAN_SNAPSHOT" \
            -v "$here/export-sysroot.sh:/export-sysroot.sh:ro" \
            "$BUILDER_IMAGE" sh /export-sysroot.sh | tar -xf - -C "$stage"
        mv "$stage" "$sysroot"
    fi
    printf '%s\n' "$sysroot"
)
