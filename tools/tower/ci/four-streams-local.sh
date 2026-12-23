#!/bin/bash
# Assemble this revision of the probe from the owner's already downloaded v1 media.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
fail() { echo "HOLD $*" >&2; exit 2; }
[[ $EUID != 0 && $# -ge 2 ]] || fail 'Usage: four-streams-local.sh LOCAL_V1.run --verify | --run WAN_IPV4 [SITE_CIDR ...]'
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
media=$(realpath -e -- "$1") || fail 'Missing local v1 package.'
shift
case "$1" in
    --verify) [[ $# == 1 ]] || fail 'Unexpected verification arguments.' ;;
    --run) [[ $# -ge 2 ]] || fail 'Supply the router public IPv4.' ;;
    *) fail 'Choose --verify or --run.' ;;
esac
[[ -f $media && -r $media && $(stat -Lc %s -- "$media") == 213822593 ]] || fail 'Unexpected v1 package type or size.'
work=$(mktemp -d)
work=$(realpath -e -- "$work")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
cd -- "$work"
# Verify a private snapshot, then extract only the named members from that same file.
cp --reflink=auto -- "$media" original.run
echo '2507d8dfacbd1f7c34e890c08c93d1e972c0e525a6fb0ba2d7cc50670ce660fa  original.run' |
    sha256sum -c --status || fail 'Local v1 package digest mismatch.'
line=$(awk '/^__FOUR_STREAM_PAYLOAD__$/ {print NR+1; exit}' original.run)
[[ $line =~ ^[0-9]+$ ]] || fail 'Missing verified payload.'
tail -n +"$line" original.run | tar -xf - --no-same-owner -- vmlinuz initrd.gz client.cpio.gz busybox proxy-link.sh
rm -- original.run
if [[ $1 == --verify ]]; then echo 'PASS verified local v1 media and extracted five members'; exit 0; fi
cp -- "$src/four-streams.sh" .
/bin/bash ./four-streams.sh "$@"
