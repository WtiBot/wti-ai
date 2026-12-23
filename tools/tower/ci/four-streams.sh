#!/usr/bin/env bash
# One credential-free TLS measurement. A fresh VM receives four byte streams.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
fail() { printf 'HOLD %s\n' "$*" >&2; exit 2; }
[[ $EUID != 0 && $# -ge 2 ]] || fail 'Run as the owner: four-streams.sh --run ROUTER_WAN_IPV4 [ADDITIONAL_SITE_CIDR ...]'
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
mode=$1 wan=$2; shift 2
[[ $wan =~ ^[0-9.]{7,15}$ ]] || fail 'Supply the public WAN IPv4 observed independently at the router.'
if [[ $mode == --run ]]; then
    id=$(cat /proc/sys/kernel/random/uuid)
    unit="four-streams-$id.service"
    runtime=${XDG_RUNTIME_DIR:?A local user systemd session is required}/four-streams-$id
    load=$(systemctl --user show "$unit" -p LoadState --value) || [[ $load == not-found ]] || fail 'Cannot inspect the user service manager.'
    [[ $load == not-found && ! -e $runtime && ! -L $runtime ]] || fail 'Allocated resource name already exists.'
    stop_owned() { systemctl --user stop "$unit" >/dev/null 2>&1 || :; }
    trap 'stop_owned; exit 130' INT
    trap 'stop_owned; exit 143' TERM HUP
    rc=0
    systemd-run --user --wait --collect --pipe --quiet --unit="$unit" \
        -p Type=exec -p KillMode=control-group -p RuntimeMaxSec=160 -p TimeoutStopSec=4 \
        -p NoNewPrivileges=yes -p UMask=0077 -p "RuntimeDirectory=four-streams-$id" \
        -p RuntimeDirectoryMode=0700 -- /bin/bash "$here/four-streams.sh" --worker "$wan" "$@" </dev/null || rc=$?
    for ((attempt=0; attempt<20; attempt++)); do
        state=$(systemctl --user show "$unit" -p LoadState --value) || [[ $state == not-found ]] || fail 'Cannot verify transient-unit cleanup.'
        if [[ $state == not-found && ! -e $runtime && ! -L $runtime ]]; then
            printf 'RETIRED %s unit_absent=1 directory_absent=1\n' "$unit"
            exit "$rc"
        fi
        sleep 0.1
    done
    stop_owned
    fail "Inspect cleanup for $unit before repeating."
fi
[[ $mode == --worker && ${INVOCATION_ID:-} =~ ^[0-9a-f]{32}$ ]] || fail 'The transient owner service is required.'
st=${RUNTIME_DIRECTORY:?Missing systemd runtime directory}
[[ ${st##*/} =~ ^four-streams-([0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$ ]] || fail 'Invalid lifecycle ID.'
nonce=${BASH_REMATCH[1]}
[[ $(realpath -e -- "$st") == "$st" && $(stat -c '%u:%a' "$st") == "$EUID:700" && -z $(ls -A "$st") ]] || fail 'Expected fresh private service directory.'
cd "$st"
for cmd in ip getent jq qemu-system-x86_64 mkfifo sha256sum timeout; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
cp -- "$here"/{vmlinuz,initrd.gz,client.cpio.gz,busybox,proxy-link.sh} .
sha256sum --quiet -c - <<'HASH' || fail 'Pinned guest media or transport helper changed.'
fd1bce36d1f445baf7e5c93bf05c0eb33ae48889dddc099401f7c7f3a90ceb65  vmlinuz
475e1e235fcb23e5e466a13cd7bf94e95ef29e816ab08323d8d8037cae241640  initrd.gz
3b7c3df0ca9effddf07ea9b8ed326c770ef895f6dbcd834e4b8d905d310c8fbc  client.cpio.gz
dbac288c29ba568459550a2da9e7ae0ded6b1fc728ee9fad3044c44e62d6ac14  busybox
6270c77f1a7b3c137d91859a152cc486d9b20d7eef8c4b807413bc44af1233c3  proxy-link.sh
HASH
printf '%s\n' "$wan/32" "$@" > site
# Include directly reachable and local prefixes even when publicly numbered.
ip -4 -j route show table all | jq -er '.[]|select(.scope=="link" or .type=="local")|.dst|select(.!="default")|if contains("/") then . else .+"/32" end' >> site
sort -u site -o site
roles=(checkout api action results)
hosts=(github.com api.github.com codeload.github.com results-receiver.actions.githubusercontent.com)
# This is the same verified policy used by the v1 probe. Its output is private
# staging data only. It enforces canonical IPv4, the four roles and exclusions.
validate_manifest() {
    /bin/bash ./proxy-link.sh "$1" 00000000 10.0.0.1 10.0.0.2 3128 peer upstream "$2" "$3" probe >/dev/null
}
for i in "${!roles[@]}"; do printf '%s %s %s\n' "${roles[i]}" "${hosts[i]}" "$wan"; done > wan-check
echo 127.0.0.1/32 > reserved
validate_manifest checked wan-check reserved
read -r dev gateway < <(ip -4 -j route show default | jq -er 'select(length==1)|.[0]|select(.dev and .gateway)|[.dev,.gateway]|@tsv') || fail 'Ambiguous default uplink.'
[[ $dev =~ ^[[:alnum:]_.-]+$ && -d /sys/class/net/$dev/device ]] || fail 'Default route is not on a physical interface.'
for i in "${!roles[@]}"; do
    role=${roles[i]} host=${hosts[i]}
    # One absolute host resolver query. A trailing dot avoids DNS search suffixes.
    timeout 8 getent ahostsv4 "$host." > "dns-$role" || fail "No resolver answer for $host."
    awk 'NF<2 || NF>3 || $1 !~ /^[0-9.]+$/ || $2 !~ /^(STREAM|DGRAM|RAW)$/ {exit 1} {print $1}' \
        "dns-$role" | sort -u > "answers-$role" || fail "Malformed resolver output for $host."
    mapfile -t answers < "answers-$role"
    (( ${#answers[@]} > 0 && ${#answers[@]} <= 16 )) || fail "Unexpected IPv4 answer count for $host."
    printf '%s %s %s\n' "$role" "$host" "${answers[0]}" >> selected
done
validate_manifest cfg selected site
for i in "${!roles[@]}"; do
    role=${roles[i]}
    mapfile -t answers < "answers-$role"
    for j in "${!answers[@]}"; do
        addr=${answers[j]}
        if (( j > 0 )); then
            awk -v role="$role" -v addr="$addr" '$1==role {$3=addr} {print}' selected > candidate
            validate_manifest "alternate-$role-$j" candidate site
        fi
        ip -4 -j route get "$addr" | jq -e --arg addr "$addr" --arg dev "$dev" --arg gw "$gateway" \
            'length==1 and .[0].dst==$addr and .[0].dev==$dev and .[0].gateway==$gw and (.[0].type//"unicast")=="unicast"' >/dev/null || fail "Unexpected route for $role."
    done
done
while read -r role host addr; do printf 'PIN %s %s\n' "$host" "$addr"; done < cfg/reviewed-hosts.txt
cat client.cpio.gz >> initrd.gz
# Each relay's address comes only from the validated role manifest. There is
# no command, address, DNS lookup or port selection in the guest protocol.
relay() (
    local role=$1 addr=$2
    exec 3<"$role.out"
    IFS= read -r -n 5 -t 100 request <&3 && [[ $request == OPEN ]] || exit 1
    exec 4>"$role.in"
    printf 'READY\n' >&4
    exec env -i PATH="$PATH" LC_ALL=C "$st/busybox" nc -w 15 "$addr" 443 <&3 >&4 2>/dev/null
)
channels=(-device virtio-serial-pci)
while read -r role host addr; do
    mkfifo -m 600 "$role.in" "$role.out"
    channels+=(-chardev "pipe,id=chr$role,path=$role" -device "virtserialport,chardev=chr$role,name=fixed.$role")
    relay "$role" "$addr" &
done < cfg/reviewed-hosts.txt
# TCG is deliberate: this path needs neither a system libvirt connection nor KVM access.
env -i HOME="$st" PATH="$PATH" LC_ALL=C timeout -k 2 130 qemu-system-x86_64 \
    -name "four-streams-$nonce" -machine pc,accel=tcg -cpu max -smp 2 -m 1024 \
    -no-user-config -nodefaults -no-reboot -nic none -display none -monitor none -serial stdio \
    "${channels[@]}" -kernel vmlinuz -initrd initrd.gz -append "rdinit=/init console=ttyS0 quiet panic=-1 streamnonce=$nonce" > serial 2>&1 || fail 'Emulator failed or timed out.'
tr -d '\r' <serial > receipt
grep -Fxq "STREAM_BOUNDARY $nonce nics=0 channels=4 default_routes=0" receipt || fail 'Missing guest containment receipt.'
grep -Fxq "STREAM_DENY $nonce IPv4=no_route IPv6=no_route" receipt || fail 'Missing guest route-denial checks.'
printf 'DENIED guest direct IPv4 and IPv6 (route lookup)\n'
while read -r role host _; do
    status=$(awk -v id="$nonce" -v r="$role" '$1=="STREAM_TLS" && $2==id && $3==r && $4=="verified" && NF==5 {print $5}' receipt)
    [[ $status =~ ^([23][0-9][0-9]|401|403|404|405)$ ]] || fail "Guest TLS/HTTP did not pass for $host."
    printf 'PASS %s TLS=verified HTTP=%s\n' "$host" "$status"
done < cfg/reviewed-hosts.txt
[[ $(grep -Fxc "STREAM_RESULT $nonce complete 0" receipt) == 1 ]] || fail 'Incomplete guest receipt.'
printf 'PASS fresh VM %s, four streams, zero NICs\n' "$nonce"
# With Type=exec and KillMode=control-group, service exit retires every relay;
# systemd removes its private RuntimeDirectory on success, failure and timeout.
