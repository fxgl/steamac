#!/usr/bin/env bash
# The keychain's valid "Developer ID Application" identities, one "<SHA-1> <name>" per line; with
# STEAMAC_SIGN_IDENTITY (SHA-1 or name) only the one it names.
#
#   host/launcher/sign-identity.sh          for dist.sh, which needs exactly one
#   host/launcher/sign-identity.sh --local  what build.sh and bundle.sh sign with: the only identity's
#                                           SHA-1, else "-" (ad hoc; STEAMAC_SIGN_IDENTITY=- forces it)
#
# macOS remembers "Always Allow" (Keychain, files on removable volumes) for an ad-hoc signed app by the
# hash of its code, so it asks again after every rebuild. With a certificate it goes by the team.
set -euo pipefail

valid=$(security find-identity -v -p codesigning \
    | sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "\(Developer ID Application: .*\)"$/\1 \2/p' | sort -u)
want=${STEAMAC_SIGN_IDENTITY:-}
if [[ -n $want ]]; then
    match=$(awk -v w="$want" '$1 == w || substr($0, 42) == w' <<<"$valid")
else
    match=$valid
fi

if [[ ${1:-} != --local ]]; then
    printf '%s\n' "$match"
elif [[ -n $match && $(wc -l <<<"$match") -eq 1 ]]; then
    echo "${match%% *}"
else
    echo -
fi
