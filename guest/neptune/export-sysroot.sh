#!/bin/sh
# Run inside the existing ARM64 disk builder. Stdout is the sysroot archive.
set -eu
exec 3>&1 1>&2

# Use the builder's pinned Debian release over HTTPS. APT verifies the
# snapshot's signature and every downloaded package against the signed index.
printf 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/%s trixie main\n' \
    "$DEBIAN_SNAPSHOT" > /etc/apt/sources.list
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libdrm-dev libxcb1-dev libxcb-dri3-dev libxcb-present-dev

# Keep Debian's /lib symlink and loader for glibc linker scripts, and the
# targets of the ARM64 asm header symlinks installed by linux-libc-dev.
# Netfilter headers contain case-colliding names on macOS and aren't needed.
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
    --exclude='usr/include/linux/netfilter*' -C / -cf - \
    lib usr/include usr/lib/ld-linux-aarch64.so.1 usr/lib/aarch64-linux-gnu \
    usr/lib/gcc/aarch64-linux-gnu usr/lib/linux/uapi/arm64 >&3
