#!/bin/bash
# Template for an owner-run package; the packager substitutes the payload hash.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
case ${1:-} in
    --verify) [[ $# == 1 ]] || exit 2 ;;
    --run) [[ $EUID != 0 && $# -ge 2 ]] || { echo 'Run as your ordinary user with the router WAN IPv4.' >&2; exit 2; } ;;
    *) echo 'Usage: bash four-stream-probe.run --verify | --run ROUTER_WAN_IPV4 [OTHER_SITE_IPV4_CIDR ...]' >&2; exit 2 ;;
esac
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
line=$(awk '/^__FOUR_STREAM_PAYLOAD__$/ {print NR+1; exit}' "$0")
[[ $line =~ ^[0-9]+$ ]] || { echo 'Missing packaged media.' >&2; exit 2; }
tail -n +"$line" -- "$0" >"$dir/media.tar"
(cd "$dir"; printf '%s  media.tar\n' '@PAYLOAD_SHA256@' | sha256sum --check --status) || { echo 'Media archive hash mismatch.' >&2; exit 2; }
if [[ $1 == --verify ]]; then echo 'PASS payload SHA-256'; exit 0; fi
tar -C "$dir" --no-same-owner -xf "$dir/media.tar"
rm -- "$dir/media.tar"
/bin/bash "$dir/four-streams.sh" "$@"
exit
__FOUR_STREAM_PAYLOAD__
