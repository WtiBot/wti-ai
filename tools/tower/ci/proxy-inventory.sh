#!/usr/bin/env bash
# Hash current read-only evidence. A matching digest binds an owner's prior review.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
fail() { printf 'STOP %s\n' "$*" >&2; exit 2; }
[[ $# == 5 || $# == 6 ]] || fail 'Usage: proxy-inventory.sh capture|recheck UPLINK FOUR_HOST_PINS SITE_CIDRS WAN_IPV4 [REVIEWED_SHA256]'
mode=$1 uplink=$2 pins=$3 site=$4 wan=$5
[[ ( $mode == capture && $# == 5 ) || ( $mode == recheck && $# == 6 && $6 =~ ^[0-9a-f]{64}$ ) ]] || fail 'Invalid mode or missing inventory digest.'
[[ $EUID == 0 ]] || fail 'Requires owner read-only root inventory.'
[[ $uplink =~ ^[A-Za-z][A-Za-z0-9_-]{0,14}$ && $uplink != lo && -d /sys/class/net/$uplink/device ]] || fail 'Expected a physical uplink.'
[[ -f $pins && -f $site && $wan =~ ^[0-9.]+$ ]] || fail 'Provide pins, site exclusions and an independently observed WAN address.'
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
st=$(mktemp -d)
trap 'rm -rf -- "$st"' EXIT
cp -- "$pins" "$st/pins"
cp -- "$site" "$st/site"
cd "$st"
grep -Fxq "$wan/32" site || fail 'WAN public /32 missing from protected site list.'
# These two offline renders use dummy addresses only for syntax and pin validation.
# A second manifest checks that the WAN address itself is canonical public unicast.
"$here/proxy-link.sh" cfg 00000000 10.0.0.1 10.0.0.2 3128 guest uplink pins site probe >/dev/null
awk -v w="$wan" '$1=="api" {$3=w} {print}' pins > wan-check
echo 127.0.0.1/32 > reserved
"$here/proxy-link.sh" check 00000000 10.0.0.1 10.0.0.2 3128 guest uplink wan-check reserved probe >/dev/null
for tool in nft bpftool ethtool tc ip bridge virsh ss iptables-legacy-save ip6tables-legacy-save; do
    command -v "$tool" >/dev/null || fail "Missing inspection tool $tool"
done
mkdir evidence
cp cfg/reviewed-hosts.txt site evidence/
printf '%s %s\n' "$uplink" "$wan" > evidence/selection
cat /proc/sys/kernel/random/boot_id > evidence/boot
[[ $(cat /proc/sys/net/ipv4/ip_forward) == 1 && $(cat /proc/sys/net/ipv6/conf/all/forwarding) == 0 ]] || fail 'Forwarding state differs from reviewed topology.'
nft --stateless --json list ruleset | jq -Sc . > evidence/nft
jq -e '[.nftables[]|select(has("flowtable"))]|length==0' evidence/nft >/dev/null || fail 'nft flowtable present.'
for family in iptables ip6tables; do
    # Drop generation timestamps only. Stop even on a legacy built-in DROP.
    "${family}-legacy-save" | sed '/^#/d;/^[[:space:]]*$/d' > "evidence/$family"
    if grep -Ev '^(\*[a-z]+|COMMIT|:[A-Z]+ ACCEPT \[[0-9]+:[0-9]+\])$' "evidence/$family" | grep . >/dev/null; then fail "Legacy $family policy requires review"; fi
done
if command -v ufw >/dev/null; then
    ufw status > evidence/ufw
    grep -Fxq 'Status: inactive' evidence/ufw || fail 'Active or unknown UFW state.'
else
    echo absent > evidence/ufw
fi
bpftool -j net show | jq -Sc . > evidence/bpf
jq -e 'type=="array" and length>0 and all(.[];type=="object" and has("xdp") and all(.[];.==[]))' evidence/bpf >/dev/null || fail 'BPF attachment or unknown inspection schema.'
ethtool -k "$uplink" > evidence/offload
for feature in hw-tc-offload l2-fwd-offload; do
    grep -Eq "^$feature: off( \\[fixed\\])?$" evidence/offload || fail "Cannot establish disabled $feature."
done
for dir in ingress egress; do
    tc -j filter show dev "$uplink" "$dir" | jq -ce 'select(.==[])' > "evidence/tc-$dir" || fail "Filter on uplink $dir or unknown output."
done
tc -j qdisc show dev "$uplink" | jq -Sc . > evidence/qdisc
jq -e 'type=="array" and all(.[]; .kind=="mq" or .kind=="fq_codel" or .kind=="pfifo_fast" or .kind=="noqueue")' evidence/qdisc >/dev/null || fail 'Unsupported uplink traffic control.'
ip -j link show | jq -Sc '[.[]|{ifindex,ifname,master,link,address,link_type,flags}]' > evidence/links
ip -j addr show | jq -Sc '[.[]|{ifname,addr_info:[.addr_info[]|{family,local,prefixlen,scope}]}]' > evidence/addresses
for family in 4 6; do
    ip "-$family" -j rule show | jq -Sc . > "evidence/rules$family"
    jq -e 'type=="array" and all(.[]; (.table=="local" and .priority==0) or (.table=="main" and .priority==32766) or (.table=="default" and .priority==32767))' "evidence/rules$family" >/dev/null || fail 'Custom policy routing.'
    ip "-$family" -j route show table all | jq -Sc 'map(del(.expires))' > "evidence/routes$family"
done
while read -r role host addr; do
    getent ahostsv4 "$host" | awk '{print $1}' | sort -u > "evidence/dns-$role"
    grep -Fxq "$addr" "evidence/dns-$role" || fail "Current resolver disagrees with pin for $role."
    ip -4 -j route get "$addr" | jq -ce --arg dev "$uplink" 'select(length==1 and .[0].dev==$dev and .[0].gateway and (.[0].type//"unicast")=="unicast")|map(del(.cache,.uid))' > "evidence/path-$role" || fail "Unexpected route for $role."
done < cfg/reviewed-hosts.txt
bridge -j link show | jq -Sc . > evidence/bridges
ip tuntap show > evidence/taps
v=(virsh --readonly -c qemu:///system)
"${v[@]}" list --all --uuid | sort > evidence/domains
"${v[@]}" net-list --all --uuid | sort > evidence/networks
while read -r id; do [[ -z $id ]] || "${v[@]}" domiflist "$id" > "evidence/if-$id"; done < evidence/domains
while read -r id; do [[ -z $id ]] || "${v[@]}" net-dumpxml "$id" > "evidence/net-$id"; done < evidence/networks
ss -H -lntu | sort > evidence/listeners
(cd evidence && sha256sum -- *) > digest.list
read -r digest _ < <(sha256sum digest.list)
if [[ $mode == recheck ]]; then
    [[ $digest == "$6" ]] || fail 'Owner-reviewed inventory changed.'
    printf 'MATCH %s\n' "$digest"
else
    # Emit evidence, not merely a digest for blind approval. Owner retains locally.
    for file in evidence/*; do printf '\n[%s]\n' "${file#evidence/}"; cat "$file"; done
    printf '\nREVIEW_SHA256 %s\n' "$digest"
fi
