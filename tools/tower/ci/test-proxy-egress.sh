#!/usr/bin/env bash
# Packet-level fixture for a disposable Linux machine with CAP_SYS_ADMIN/NET_ADMIN.
# Run from its console. The controller namespace and both peer links are synthetic.
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
if [[ $# == 0 || ( $# == 1 && ( $1 == --routed || $1 == --masquerade ) ) ]]; then
    exec unshare --mount --propagation private --net --ipc --pid --fork --mount-proc -- bash "$0" --isolated "$(readlink /proc/self/ns/net)" "$(readlink /proc/self/ns/mnt)" "${1:---direct}"
fi
[[ $# == 4 && $1 == --isolated && $EUID == 0 && $(readlink /proc/self/ns/net) != "$2" && $(readlink /proc/self/ns/mnt) != "$3" ]]
mode=$4
[[ $mode == --direct || $mode == --routed || $mode == --masquerade ]]
[[ $(ip -o link show | wc -l) == 1 && $(ip -o link show lo) ]]
ip link set lo up
mount --make-rprivate /
mount -t tmpfs -o mode=1777 tmpfs /dev/shm
mount -t tmpfs -o mode=0755 tmpfs /run
st=$(mktemp -d /run/egress.XXXXXXXX)
chmod 0755 "$st"
pids=()
cleanup() {
    local p ns
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null || :; done
    for ns in guest proxy origin; do
        if ip netns pids "$ns" >/dev/null 2>&1; then
            while read -r p; do if [[ -n $p ]]; then kill "$p" 2>/dev/null || :; fi; done < <(ip netns pids "$ns")
            ip netns del "$ns"
        fi
    done
}
trap cleanup EXIT
cd "$st"
cat > pins <<'PINS'
checkout github.com 11.22.33.10
api api.github.com 11.22.33.11
action codeload.github.com 11.22.33.12
results results-receiver.actions.githubusercontent.com 11.22.33.13
control fixture.actions.githubusercontent.com 11.22.33.14
blob fixtureonly.blob.core.windows.net 11.22.33.15
PINS
echo 11.22.33.99/32 > site
g=10.44.55.1 p=10.44.55.2 port=3128 tag=aabbccdd
if [[ $mode == --direct ]]; then
    "$here/proxy-link.sh" cfg "$tag" "$g" "$p" "$port" peer uplink pins site job
else
    sed -i '/^control /d; /^blob /d' pins
    "$here/routed-tap.sh" cfg "$tag" "$g" "$p" "$port" peer uplink pins site outside 10.50.0.2 "${mode#--}"
    source "$here/test-routed-tap.inc"
fi
chmod 0755 cfg
chmod 0644 "cfg/tower-$tag.hosts"
for ns in guest proxy origin; do ip netns add "$ns"; ip -n "$ns" link set lo up; done
ip link add tb$tag type bridge
ip link set tb$tag up
for pair in "guest tg$tag guest0" "proxy tp$tag peer"; do
    read -r ns tap dev <<<"$pair"
    ip link add "$tap" type veth peer name "$dev" netns "$ns"
    ip link set "$tap" master tb$tag
    ip link set "$tap" up
done
ip -n guest link set guest0 address 02:01:aa:bb:cc:dd
ip -n proxy link set peer address 02:02:aa:bb:cc:dd
ip netns exec guest bash cfg/guest-address.sh guest0
ip netns exec proxy bash cfg/proxy-address.sh peer
nft -f cfg/link.nft
if [[ $mode == --direct ]]; then
    ip -n proxy link add uplink type veth peer name source netns origin
    ip -n proxy addr add 11.22.33.1/24 dev uplink
    ip -n proxy link set uplink up
    ip -n origin link set source up
    ip -n origin addr add 11.22.33.2/24 dev source
else
    routed_setup
fi
blocked=(11.22.33.99 11.22.33.98 10.88.0.7 100.64.8.9 169.254.169.254)
while read -r _ _ addr; do ip -n origin addr add "$addr/32" dev lo; done < pins
for addr in "${blocked[@]}"; do
    ip -n origin addr add "$addr/32" dev lo
    if [[ $mode == --direct ]]; then ip -n proxy route replace "$addr/32" via 11.22.33.2 dev uplink; fi
done
if [[ $mode == --direct ]]; then
    ip -n proxy addr add fd42::1/64 dev uplink nodad
    ip -n origin addr add fd42::2/64 dev source nodad
fi
mkdir web
echo SYNTHETIC-ORIGIN > web/ok
ip netns exec origin busybox httpd -f -p 443 -h "$st/web" &
pids+=("$!")
ip netns exec origin busybox httpd -f -p 53 -h "$st/web" &
pids+=("$!")
# Ensure the fixture destinations really have a service before enforcing policy.
curl_cmd=(curl -q --max-time 3 --connect-timeout 1 --silent --show-error)
sleep 0.3
if [[ $mode == --direct ]]; then
    [[ $(ip netns exec proxy "${curl_cmd[@]}" --noproxy '*' 'http://11.22.33.10:53/ok') == SYNTHETIC-ORIGIN ]]
    for addr in "${blocked[@]}"; do
        got=$(ip netns exec proxy "${curl_cmd[@]}" --noproxy '*' "http://$addr:443/ok")
        [[ $got == SYNTHETIC-ORIGIN ]]
    done
    got=$(ip netns exec proxy "${curl_cmd[@]}" --noproxy '*' 'http://[fd42::2]:443/ok')
    [[ $got == SYNTHETIC-ORIGIN ]]
else
    routed_verify
fi
ip netns exec proxy nft -f cfg/proxy.nft
# Replace the hosts-file pathname only. All ACLs/addresses/ports are the renderer's.
sed "s@^hosts_file .*@hosts_file $st/cfg/tower-$tag.hosts@" cfg/squid.conf > squid.conf
chmod 0755 "$st/web"
mkdir state
chown proxy state
cat >> squid.conf <<CFG
pid_filename $st/state/squid.pid
cache_log $st/state/cache.log
coredump_dir $st/state
pinger_enable off
icp_port 0
htcp_port 0
CFG
chmod 0644 squid.conf
ip netns exec proxy squid -N -f "$st/squid.conf" > "$st/squid.out" 2>&1 &
pids+=("$!")
for ((i=0;i<60;i++)); do
    if ip netns exec proxy ss -ltn | grep -F "$p:$port" >/dev/null; then break; fi
    sleep 0.1
done
through=(ip netns exec guest "${curl_cmd[@]}" --noproxy '' --proxy "http://$p:$port" --proxytunnel)
while read -r role host _; do
    got=$("${through[@]}" "http://$host:443/ok") || { cat "$st/squid.out" "$st/state/cache.log" >&2; exit 1; }
    [[ $got == SYNTHETIC-ORIGIN ]]
    echo "PASS CONNECT $role bytes returned"
done < pins
for dest in other.blob.core.windows.net unused.actions.githubusercontent.com example.invalid 10.88.0.7 100.64.8.9 169.254.169.254 11.22.33.99 '[fd42::2]' github.com:8443; do
    if [[ $dest != github.com:8443 ]]; then dest="$dest:443"; fi
    code=$("${through[@]}" -o /dev/null -w '%{http_connect}' "http://$dest/" 2>/dev/null || :)
    [[ $code == 403 ]] || { echo "Unexpected CONNECT status $code for $dest"; exit 1; }
done
code=$(ip netns exec guest "${curl_cmd[@]}" --noproxy '' --proxy "http://$p:$port" -o /dev/null -w '%{http_code}' http://github.com/)
[[ $code == 403 ]]
echo 'PASS unapproved CONNECT names, literal IPs, ports and plain HTTP denied'
deny_tcp() {
    local ns=$1 host=$2 port=$3
    if ip netns exec "$ns" timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
        echo "Unexpected direct connection: $ns $host $port"; exit 1
    fi
}
# Attempt a deliberately added route inside the synthetic guest: the L2 boundary must still deny it.
ip -n guest route add 11.22.33.0/24 via "$p" dev guest0 onlink
for addr in 11.22.33.10 "$p"; do deny_tcp guest "$addr" 443; done
# Simulate a listening controller on this private fixture bridge. Even a static
# neighbor and the correct MAC must not give the guest host access.
ip addr add 10.44.55.254/32 dev tb$tag
busybox httpd -f -p 10.44.55.254:443 -h "$st/web" &
pids+=("$!")
ip -n guest route add 10.44.55.254/32 dev guest0
bmac=$(ip -o link show tb$tag | awk '{for(i=1;i<=NF;i++)if($i=="link/ether")print $(i+1)}')
ip -n guest neigh replace 10.44.55.254 lladdr "$bmac" nud permanent dev guest0
[[ $("${curl_cmd[@]}" --noproxy '*' http://10.44.55.254:443/ok) == SYNTHETIC-ORIGIN ]]
deny_tcp guest 10.44.55.254 443
nft list chain bridge trial_$tag input | grep -Eq 'counter packets [1-9][0-9]* bytes [0-9]+ drop'
for addr in "${blocked[@]}" fd42::2; do deny_tcp proxy "$addr" 443; done
# TCP/UDP DNS to an otherwise approved IP must be dropped on the proxy uplink.
deny_tcp proxy 11.22.33.10 53
deny_tcp guest "$p" 53
bridge_drops() { nft list chain bridge trial_$tag forward | awk '/counter packets/ && /drop/ {for(i=1;i<=NF;i++)if($i=="packets") n+=$(i+1)} END{print n+0}'; }
before=$(bridge_drops)
ip netns exec guest bash -c 'echo query >/dev/udp/$1/53' _ "$p" || :
(( $(bridge_drops) > before ))
ip -n guest addr add fd43::1/64 dev guest0 nodad
ip -n proxy addr add fd43::2/64 dev peer nodad
ip -n guest -6 neigh replace fd43::2 lladdr 02:02:aa:bb:cc:dd nud permanent dev guest0
before=$(bridge_drops)
deny_tcp guest fd43::2 "$port"
(( $(bridge_drops) > before ))
drops() { ip netns exec proxy nft list chain inet proxy_$tag output | awk '/counter packets/ && /drop/ {for(i=1;i<=NF;i++)if($i=="packets") n+=$(i+1)} END{print n+0}'; }
before=$(drops)
ip netns exec proxy bash -c 'echo query >/dev/udp/11.22.33.10/53' || :
(( $(drops) > before ))
nft list chain bridge trial_$tag forward | grep -Eq 'counter packets [1-9][0-9]* bytes [0-9]+ drop'
echo 'PASS direct guest TCP, proxy site/LAN/tailnet/metadata/unapproved IPv4, IPv6 and DNS denied'

if [[ $mode != --direct ]]; then
    # A cleartext HTTP fixture on port 443 cannot produce a successful TLS receipt.
    if ip netns exec guest bash cfg/probe-fixed.sh --probe >report 2>&1; then exit 1; fi
    grep -Fxq 'FAIL transport github.com' report
    routed_retire
    probe_contract
fi
