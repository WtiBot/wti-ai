#!/usr/bin/env bash
# Render only. No virsh, nft or daemon invocation.
set -euo pipefail
umask 077
[[ $# == 5 ]] || { echo 'Usage: proxy-link.sh NEW_DIR HEX_SUFFIX GUEST_IP PROXY_IP PORT' >&2; exit 2; }
out=$1 tag=$2 guest=$3 proxy=$4 port=$5
[[ $tag =~ ^[0-9a-f]{8}$ && $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port >= 1024 && port <= 65535 )) || exit 2
for address in "$guest" "$proxy"; do
    [[ $address =~ ^10\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.([1-9][0-9]{0,2})$ ]] ||
        { echo 'Use two distinct owner-selected unused 10/8 addresses.' >&2; exit 2; }
    (( BASH_REMATCH[1]<256 && BASH_REMATCH[2]<256 && BASH_REMATCH[3]<255 )) || exit 2
done
[[ $guest != "$proxy" ]] || exit 2
bridge=tb$tag; gt=tg$tag; pt=tp$tag; net=tower-ci-$tag
macpart=${tag:0:2}:${tag:2:2}:${tag:4:2}:${tag:6:2}
gm=02:01:$macpart; pm=02:02:$macpart
mkdir -- "$out"
cd -- "$out"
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
acl github dstdomain -n github.com api.github.com codeload.github.com .actions.githubusercontent.com .blob.core.windows.net
acl special dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4 ::1/128 fc00::/7 fe80::/10 ff00::/8
http_access deny !client
http_access deny !tunnel
http_access deny !tlsport
http_access deny !github
http_access deny special
http_access allow client
http_access deny all
cache deny all
access_log none
SQUID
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
printf 'Generated %s, port %s; link is inactive. Review the upstream isolation gate in GUEST-STAGE.md.\n' "$net" "$port"
