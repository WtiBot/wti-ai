#!/usr/bin/env bash
# Render only. No virsh, nft or daemon invocation.
set -euo pipefail
umask 077
export LC_ALL=C
fail() { echo "Stopped: $*" >&2; exit 2; }
[[ $# == 10 ]] || fail 'Usage: proxy-link.sh NEW_DIR HEX_SUFFIX GUEST_IP PROXY_IP PORT PROXY_PEER_IF UPLINK_IF HOST_PINS PROTECTED_V4 probe|job'
out=$1 tag=$2 guest=$3 proxy=$4 port=$5
[[ $tag =~ ^[0-9a-f]{8}$ && $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port >= 1024 && port <= 65535 )) || exit 2
for address in "$guest" "$proxy"; do
    [[ $address =~ ^10\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.([1-9][0-9]{0,2})$ ]] ||
        { echo 'Use two distinct owner-selected unused 10/8 addresses.' >&2; exit 2; }
    (( BASH_REMATCH[1]<256 && BASH_REMATCH[2]<256 && BASH_REMATCH[3]<255 )) || exit 2
done
[[ $guest != "$proxy" ]] || exit 2
peer_if=$6 uplink=$7 pins=$8 protected=$9 mode=${10}
[[ $mode == probe || $mode == job ]] || fail 'Use probe or job mode.'
for nic in "$peer_if" "$uplink"; do
    [[ $nic =~ ^[a-zA-Z][a-zA-Z0-9_-]{0,14}$ && $nic != lo ]] || fail 'Invalid proxy interface.'
done
[[ $peer_if != "$uplink" && -f $pins && -r $pins && -f $protected && -r $protected ]] || fail 'Require distinct interfaces and two readable policy files.'

# Convert strictly canonical dotted decimal IPv4 for CIDR checks before rendering.
ipv4_num() {
    local value=$1 octet n=0
    local re='(0|[1-9][0-9]{0,2})'
    [[ $value =~ ^$re\.$re\.$re\.$re$ ]] || return 1
    local -a parts
    IFS=. read -r -a parts <<< "$value"
    for octet in "${parts[@]}"; do
        (( octet <= 255 )) || return 1
        n=$(( (n << 8) | octet ))
    done
    printf '%s\n' "$n"
}
special=(0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
    192.0.0.0/24 192.0.2.0/24 192.31.196.0/24 192.52.193.0/24 192.88.99.0/24 192.168.0.0/16
    192.175.48.0/24 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4)
for policy in "$pins" "$protected"; do
    cmp -s -- "$policy" <(tr -d '\000' < "$policy") || fail 'Policy inputs must be plain text without NUL bytes.'
done
site=()
while IFS= read -r cidr || [[ -n $cidr ]]; do
    [[ $cidr == */* ]] || fail 'Expected one canonical site IPv4 CIDR per line.'
    net=$(ipv4_num "${cidr%/*}") || fail 'Invalid site network.'
    bits=${cidr#*/}
    [[ $bits =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] && (( ((net >> (32-bits)) << (32-bits)) == net )) || fail 'Invalid prefix or host bits in site CIDR.'
    site+=("$cidr")
done < "$protected"
(( ${#site[@]} )) || fail 'Site exclusions are required, including the home public/hairpin address.'
roles=() names=() ips=()
declare -A seen=() present=() approved_ip=()
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
while IFS=$' \t' read -r role host addr extra || [[ -n $role ]]; do
    [[ -n $role && -n $host && -n $addr && -z $extra && ${#host} -le 253 ]] || fail 'Expected role, exact hostname and IPv4 on each line.'
    if [[ $mode == probe && ( $role == control || $role == blob ) ]]; then
        fail "Role $role is excluded from the four-host probe."
    fi
    case "$role" in
        checkout) [[ $host == github.com ]] ;;
        api) [[ $host == api.github.com ]] ;;
        action) [[ $host == codeload.github.com ]] ;;
        results) [[ $host == results-receiver.actions.githubusercontent.com ]] ;;
        control) [[ $host =~ ^($label\.)+actions\.githubusercontent\.com$ && $host != results-receiver.actions.githubusercontent.com ]] ;;
        blob) [[ $host =~ ^[a-z0-9]{3,24}\.blob\.core\.windows\.net$ ]] ;;
        *) false ;;
    esac || fail 'Hostname does not match the approved role or syntax.'
    [[ ! ${seen[$host]+yes} ]] || fail "Duplicate hostname: $host"
    ip_num=$(ipv4_num "$addr") || fail 'Noncanonical destination IPv4.'
    for cidr in "${special[@]}" "${site[@]}"; do
        net=$(ipv4_num "${cidr%/*}"); bits=${cidr#*/}
        (( ip_num >> (32-bits) != net >> (32-bits) )) || fail "Blocked destination for $host"
    done
    seen[$host]=1 present[$role]=1 approved_ip[$addr]=1
    roles+=("$role"); names+=("$host"); ips+=("$addr")
done < "$pins"
required=(checkout api action results)
if [[ $mode == job ]]; then required+=(control blob); fi
for role in "${required[@]}"; do [[ ${present[$role]+yes} ]] || fail "Missing reviewed $role pin."; done
bridge=tb$tag; gt=tg$tag; pt=tp$tag; net=tower-ci-$tag
macpart=${tag:0:2}:${tag:2:2}:${tag:4:2}:${tag:6:2}
gm=02:01:$macpart; pm=02:02:$macpart
parent=$(cd -- "$(dirname -- "$out")" && pwd -P)
out=$parent/$(basename -- "$out")
[[ ! -e $out && ! -L $out ]] || fail 'Choose a new output directory.'
build=$(mktemp -d -- "$parent/.tower-link.XXXXXXXX")
trap 'if [[ -d $build ]]; then rm -rf -- "$build"; fi' EXIT
cd -- "$build"
cat > network.xml <<XML
<network><name>$net</name><bridge name="$bridge" stp="off" delay="0"/><dns enable="no"/></network>
XML
iface() { printf '<interface type="network"><mac address="%s"/><source network="%s"/><target dev="%s"/><model type="virtio"/></interface>\n' "$1" "$net" "$2"; }
iface "$gm" "$gt" > guest-nic.xml; iface "$pm" "$pt" > proxy-nic.xml
cat > link.nft <<NFT
create table bridge trial_$tag
add chain bridge trial_$tag input { type filter hook input priority -100; policy accept; }
add chain bridge trial_$tag output { type filter hook output priority -100; policy accept; }
add chain bridge trial_$tag forward { type filter hook forward priority -100; policy accept; }
add rule bridge trial_$tag input iifname { "$gt", "$pt" } counter drop
add rule bridge trial_$tag output oifname { "$gt", "$pt" } counter drop
add rule bridge trial_$tag forward iifname "$gt" oifname "$pt" ether saddr $gm ether daddr $pm ip saddr $guest ip daddr $proxy tcp dport $port ct state { new, established } ct direction original counter accept
add rule bridge trial_$tag forward iifname "$pt" oifname "$gt" ether saddr $pm ether daddr $gm ip saddr $proxy ip daddr $guest tcp sport $port ct state established ct direction reply counter accept
add rule bridge trial_$tag forward iifname { "$gt", "$pt" } counter drop
add rule bridge trial_$tag forward oifname { "$gt", "$pt" } counter drop
NFT
cat > squid.conf <<SQUID
http_port $proxy:$port
visible_hostname trial-proxy
acl client src $guest/32
acl tunnel method CONNECT
acl tlsport port 443
hosts_file /etc/squid/tower-$tag.hosts
dns_nameservers 127.0.0.1
acl github dstdomain -n ${names[*]}
http_access deny !client
http_access deny !tunnel
http_access deny !tlsport
http_access deny !github
SQUID
for i in "${!names[@]}"; do
    printf '%s %s\n' "${ips[i]}" "${names[i]}" >> "tower-$tag.hosts"
    printf '%s %s %s\n' "${roles[i]}" "${names[i]}" "${ips[i]}" >> reviewed-hosts.txt
    printf 'acl name%s dstdomain -n %s\nacl addr%s dst %s/32\nhttp_access allow name%s addr%s\n' \
        "$i" "${names[i]}" "$i" "${ips[i]}" "$i" "$i" >> squid.conf
done
cat >> squid.conf <<SQUID
http_access deny all
cache deny all
access_log none
SQUID
# This table is for the dedicated disposable proxy guest only; a host-wide drop
# policy is intentional. Independent enforcement on the uplink is still required.
join_set() { local IFS=,; printf '%s' "$*"; }
cat > proxy.nft <<NFT
create table inet proxy_$tag
add set inet proxy_$tag blocked4 { type ipv4_addr; flags interval; auto-merge; }
add element inet proxy_$tag blocked4 { $(join_set "${special[@]}" "${site[@]}") }
add set inet proxy_$tag approved4 { type ipv4_addr; }
add element inet proxy_$tag approved4 { $(join_set "${!approved_ip[@]}") }
add chain inet proxy_$tag input { type filter hook input priority -100; policy drop; }
add chain inet proxy_$tag output { type filter hook output priority -100; policy drop; }
add chain inet proxy_$tag forward { type filter hook forward priority -100; policy drop; }
add rule inet proxy_$tag input iifname "$peer_if" ip saddr $guest ip daddr $proxy tcp dport $port ct direction original ct state { new, established } counter accept
add rule inet proxy_$tag output oifname "$peer_if" ip saddr $proxy ip daddr $guest tcp sport $port ct direction reply ct state established counter accept
add rule inet proxy_$tag output oifname "$uplink" ip daddr @blocked4 counter drop
add rule inet proxy_$tag output oifname "$uplink" ip daddr @approved4 tcp dport 443 ct direction original ct state { new, established } counter accept
add rule inet proxy_$tag input iifname "$uplink" ip saddr @approved4 tcp sport 443 ct direction reply ct state established counter accept
add rule inet proxy_$tag output counter drop
add rule inet proxy_$tag input counter drop
add rule inet proxy_$tag forward counter drop
NFT
# The peers have a single host route and static neighbor on this isolated link.
peer_config() {
    cat <<CFG
#!/usr/bin/env bash
set -euo pipefail
[[ \$# == 1 && \$1 =~ ^[a-zA-Z0-9_.-]+$ ]] || exit 2
nic=\$1
[[ \$(cat "/sys/class/net/\$nic/address") == "$4" ]] || { echo 'Wrong trial MAC' >&2; exit 1; }
ip link set dev "\$nic" up
ip address add "$1/32" dev "\$nic"
ip route add "$2/32" scope link dev "\$nic" src "$1"
ip neigh replace "$2" lladdr "$3" nud permanent dev "\$nic"
CFG
}
peer_config "$guest" "$proxy" "$pm" "$gm" > guest-address.sh
peer_config "$proxy" "$guest" "$gm" "$pm" > proxy-address.sh
chmod 700 guest-address.sh proxy-address.sh
cd -- "$parent"
mv -nT -- "$build" "$out"
[[ ! -e $build ]] || fail 'Output directory appeared during render.'
trap - EXIT
printf 'Generated %s, port %s; link is inactive. Review the upstream isolation gate in GUEST-STAGE.md.\n' "$net" "$port"
