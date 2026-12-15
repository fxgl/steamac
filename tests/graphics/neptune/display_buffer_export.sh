#!/bin/sh
# Tekken 8 (#167). The D3D9 probe reaches the same Neptune swapchain through Dozen.
set -eu
echo 'Neptune exports X11 display buffers without mapping errors [graphics][games][tekken-8][neptune][display-buffer-export]'

# Present can succeed even when Neptune drops the frames without an X11 connection.
grep -Fq 'neptune unixlib wsi: initialized for window' "$1" || {
    echo "No Neptune window in $1" >&2
    exit 1
}

# The kernel reports a failed RESOURCE_MAP_BLOB even if all 120 presents succeed.
awk '
    /SteamAC Dozen probes begin/ { active = 1 }
    active && /response 0x1200 \(command 0x208\)/ { print; failed = 1 }
    active && /SteamAC Dozen probes end/ { complete = 1; active = 0 }
    END { exit !complete || failed }
' "$2" || {
    echo "Expected a complete probe run without RESOURCE_MAP_BLOB errors in $2" >&2
    exit 1
}
