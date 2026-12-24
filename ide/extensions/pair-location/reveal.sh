#!/usr/bin/env bash
# reveal.sh PRIVATE_EXCHANGE WORKSPACE_RELATIVE_FILE ANCHOR_LINE ANCHOR_COL [ACTIVE_LINE ACTIVE_COL]
set -euo pipefail
umask 077
[[ $# == 4 || $# == 6 ]] || { echo "usage: $0 exchange file line column [end-line end-column]" >&2; exit 2; }
dir=$1 file=$2
[[ -d $dir && ! -L $dir && $(stat -c '%a:%u' -- "$dir") == "700:$(id -u)" ]] ||
    { echo 'The pairing exchange must be an owner-only directory.' >&2; exit 1; }
a=$3 b=$4 c=${5:-$3} e=${6:-$4}
for point in "$a" "$b" "$c" "$e"; do
    [[ $point =~ ^[1-9][0-9]{0,6}$ && $point -le 1000000 ]] ||
        { echo 'Use 1-based coordinates.' >&2; exit 2; }
done
current=$dir/current.json
[[ -f $current && ! -L $current && $(stat -c %s -- "$current") -le 4096 ]] ||
    { echo 'Start pairing in Theia first.' >&2; exit 1; }
now=$(date +%s%3N)
session=$(jq -er --argjson now "$now" 'select(.version == 1 and (.capturedAt | type) == "number" and .capturedAt >= ($now-3000) and .capturedAt <= $now and (.session | type) == "string") | .session' "$current") ||
    { echo 'Pairing has stopped or the location is stale.' >&2; exit 1; }
id=$(cat /proc/sys/kernel/random/uuid)
tmp=$(mktemp "$dir/.reveal.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
jq -n --arg session "$session" --arg id "$id" --arg file "$file" \
  --argjson until "$((now+8000))" --argjson a "$a" --argjson b "$b" --argjson c "$c" --argjson d "$e" \
  '{version:1,session:$session,id:$id,expiresAt:$until,file:$file,anchor:{line:$a,column:$b},active:{line:$c,column:$d}}' > "$tmp"
mv -fT -- "$tmp" "$dir/reveal.json"
printf 'Queued reveal %s; confirm it in current.json.\n' "$id"
