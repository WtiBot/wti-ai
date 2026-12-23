#!/usr/bin/env bash
# Opt-in lifecycle inside the zero-NIC TCG lab only. No libvirt client.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
fail() { printf 'HOLD %s\n' "$*" >&2; exit 2; }
[[ $EUID == 0 ]] && grep -qw tower_ci_lab=1 /proc/cmdline || fail 'Requires the disposable lab boot.'
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
for cmd in ip nft unshare mount curl squid busybox ss; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
case ${1:-} in
    --run)
        [[ $# == 1 ]] || fail 'Unexpected arguments.'
        action=none cut=none ;;
    --inject)
        [[ $# == 3 && $2 =~ ^(fail|term|hold)$ && $3 =~ ^(preflight|names|links|bridge-guard|host-guard|proxy-guard|forward|services|probe)$ ]] || fail 'Unknown injection point.'
        action=$2 cut=$3 ;;
    --private)
        [[ $# == 5 && $$ == 1 && $(readlink /proc/self/ns/net) != "$4" && $(readlink /proc/self/ns/mnt) != "$5" ]] || fail 'Private controller required.'
        action=$2 cut=$3 ;;
    *) fail 'Use --run in the test guest.' ;;
esac
checkpoint() {
    printf 'STAGE %s\n' "$1"
    if [[ $cut == "$1" ]]; then
        case $action in
            fail) exit 71 ;;
            term) kill -TERM "$$" ;;
            hold) while :; do sleep 1; done ;;
        esac
    fi
}
trap 'exit 143' TERM
trap 'exit 130' INT
if [[ $1 != --private ]]; then
    # Permit the integration test's down, unaddressed sentinel bridge only.
    for nic in /sys/class/net/*; do
        case ${nic##*/} in
            lo) ;;
            keep0) [[ -d $nic/bridge && $(cat "$nic/operstate") == down && -z $(ls -A "$nic/brif") && -z $(ip -o addr show dev keep0) ]] || fail 'Unexpected sentinel';;
            *) fail 'Lab has an external or unknown interface';;
        esac
    done
    [[ -z $(ip -4 route show default) && -z $(ip -6 route show default) ]] || fail 'Unexpected default route.'
    checkpoint preflight
    # Kernel ownership: PID 1 owns all descendants. Killing the outer supervisor
    # kills PID 1, which releases even partial netns/mounts/conntrack on SIGKILL.
    exec unshare --mount --propagation private --net --ipc --pid --fork --kill-child=KILL --mount-proc -- \
        bash "$0" --private "$action" "$cut" "$(readlink /proc/self/ns/net)" "$(readlink /proc/self/ns/mnt)"
fi
[[ $(ip -o link show | wc -l) == 1 && -n $(ip -o link show lo) ]] || fail 'Controller must start empty.'
# A fresh Linux netns can inherit ip_forward=1. It is empty and exclusive here.
echo 0 > /proc/sys/net/ipv4/ip_forward
[[ $(cat /proc/sys/net/ipv4/ip_forward) == 0 ]] || fail 'Private controller already forwarding.'
mount -t tmpfs -o mode=0755 tmpfs /run
mount -t tmpfs -o mode=1777 tmpfs /dev/shm
st=/run/trial
mkdir -m 755 "$st"
cd "$st"
# Fixed synthetic origin addresses from the existing exact-pin test. The origin
# owns these /32s locally; the only transit is on RFC 5737 documentation space.
cat > pins <<'PINS'
checkout github.com 11.22.33.10
api api.github.com 11.22.33.11
action codeload.github.com 11.22.33.12
results results-receiver.actions.githubusercontent.com 11.22.33.13
PINS
printf '%s\n' 192.0.2.0/24 198.51.100.0/24 203.0.113.0/24 > site
tag=$(cut -c1-8 /proc/sys/kernel/random/uuid)
mac=${tag:0:2}:${tag:2:2}:${tag:4:2}:${tag:6:2}
hostmac=02:03:$mac peermac=02:04:$mac
tap=tu$tag br=tb$tag gt=tg$tag pt=tp$tag
probe=10.44.55.1 peer=10.44.55.2 src=10.50.0.2 gw=10.50.0.1
"$here/routed-tap.sh" cfg "$tag" "$probe" "$peer" 3128 peer uplink pins site outside "$src" masquerade
chmod 0755 cfg
chmod 0644 "cfg/tower-$tag.hosts"
# Mounts, nft tables, sysctls, processes and interface names from this point on
# are private to this PID/mount/network container. No shared cleanup by name.
printf 'OWNER %s %s\n' "$tag" "$(readlink /proc/self/ns/net)"
for ns in probe proxy origin; do
    ip netns add "$ns"
    printf 'ENDPOINT %s %s\n' "$ns" "$(ip netns exec "$ns" readlink /proc/self/ns/net)"
done
checkpoint names
ip link add "$br" type bridge
ip link add "$gt" type veth peer name client netns probe
ip link add "$pt" type veth peer name peer netns proxy
ip link set "$gt" master "$br"
ip link set "$pt" master "$br"
ip link add "$tap" type veth peer name uplink netns proxy
ip link add outside type veth peer name source netns origin
ip link set "$tap" address "$hostmac"
ip -n proxy link set uplink address "$peermac"
ip -n probe link set client address "02:01:$mac"
ip -n proxy link set peer address "02:02:$mac"
checkpoint links
# No process has started and all endpoints are still down.
nft -f cfg/link.nft
checkpoint bridge-guard
nft -f cfg/host-tap.nft
checkpoint host-guard
ip netns exec proxy nft -f cfg/proxy.nft
checkpoint proxy-guard
[[ $(cat /proc/sys/net/ipv4/ip_forward) == 0 ]]
for dev in "$br" "$gt" "$pt" "$tap" outside; do
    [[ -z $(ip -o link show up dev "$dev") ]] || fail 'Link activated before guards.'
done
nft list table bridge "trial_$tag" >/dev/null
nft list table netdev "tap_$tag" >/dev/null
nft list table inet "tap_$tag" >/dev/null
ip netns exec proxy nft list table inet "proxy_$tag" >/dev/null
echo 'PASS all guards active before controller forwarding or endpoint activation'
for dev in "$br" "$gt" "$pt" "$tap" outside; do ip link set "$dev" up; done
for ns in probe proxy origin; do ip -n "$ns" link set lo up; done
ip netns exec probe bash cfg/guest-address.sh client
ip netns exec proxy bash cfg/proxy-address.sh peer
ip addr add "$gw/32" dev "$tap"
ip route add "$src/32" dev "$tap"
ip neigh replace "$src" lladdr "$peermac" nud permanent dev "$tap"
ip -n proxy link set uplink up
ip -n proxy addr add "$src/32" dev uplink
ip -n proxy route add "$gw/32" dev uplink
ip -n proxy neigh replace "$gw" lladdr "$hostmac" nud permanent dev uplink
ip addr add 192.0.2.1/30 dev outside
ip -n origin link set source up
ip -n origin addr add 192.0.2.2/30 dev source
while read -r _ _ addr; do
    ip -n origin addr add "$addr/32" dev lo
    ip route add "$addr/32" via 192.0.2.2 dev outside
    ip -n proxy route add "$addr/32" via "$gw" dev uplink
done < pins
echo 1 > /proc/sys/net/ipv4/ip_forward
checkpoint forward
mkdir -m 755 www
printf 'trial-%s\n' "$tag" > www/ok
chmod 644 www/ok
ip netns exec origin busybox httpd -f -p 443 -h "$st/www" &
sed "s@^hosts_file .*@hosts_file $st/cfg/tower-$tag.hosts@" cfg/squid.conf > squid.conf
mkdir state
chown proxy state
cat >> squid.conf <<CONF
pid_filename $st/state/squid.pid
cache_log $st/state/cache.log
coredump_dir $st/state
pinger_enable off
icp_port 0
htcp_port 0
CONF
chmod 644 squid.conf
ip netns exec proxy squid -N -f "$st/squid.conf" > squid.out 2>&1 &
server=$!
for ((i=0;i<80;i++)); do
    kill -0 "$server" || { tail -12 squid.out; fail 'Proxy exited.'; }
    if ip netns exec proxy ss -ltn | grep -F "$peer:3128" >/dev/null; then break; fi
    sleep 0.1
done
ip netns exec proxy ss -ltn | grep -F "$peer:3128" >/dev/null || fail 'Proxy startup timeout.'
checkpoint services
request=(ip netns exec probe env -i PATH=/usr/bin:/bin curl -q -s --connect-timeout 3 --max-time 6 --noproxy '' --proxy "http://$peer:3128" --proxytunnel)
while read -r role host _; do
    response=$("${request[@]}" "http://$host:443/ok")
    [[ $response == "trial-$tag" ]] || fail 'Wrong origin response.'
    echo "PASS tunnel=$role"
done < pins
# Only synthetic canaries, entirely within the emulated machine.
denied=$("${request[@]}" -o /dev/null -w '%{http_connect}' http://unlisted.invalid:443/ 2>/dev/null || :)
[[ $denied == 403 ]] || fail 'Unlisted tunnel was not denied.'
if ip netns exec probe curl -q --noproxy '*' -s --max-time 1 http://198.51.100.7:443/; then fail 'Direct connection succeeded.'; fi
checkpoint probe
# Quiesce the sole transit before PID 1 exits and the kernel retires its entire
# namespace family. This same ownership boundary holds on mid-stage termination.
ip link set "$tap" down
ip link set "$gt" down
echo "COMPLETE $tag"
