#!/usr/bin/env bash
# Render a four-host probe configuration only. Does not inspect or change a host.
set -euo pipefail
umask 077
export LC_ALL=C
fail() { echo "Stopped: $*" >&2; exit 2; }
[[ $# == 12 ]] || fail 'Usage: routed-tap.sh NEW_DIR HEX_TAG GUEST_IP PROXY_PEER_IP PORT PROXY_PEER_IF PROXY_UPLINK_IF HOST_PINS SITE_CIDRS HOST_UPLINK TRANSIT_PROXY_IP routed|masquerade'
ci=$(cd -- "$(dirname -- "$0")" && pwd -P)
out=$1 tag=$2 host_if=${10} src=${11} nat=${12}
[[ $tag =~ ^[0-9a-f]{8}$ ]] || fail 'Invalid resource tag.'
tap=tu$tag
[[ $host_if =~ ^[a-zA-Z][a-zA-Z0-9_-]{0,14}$ ]] || fail 'Invalid host uplink.'
case $host_if in lo|"$tap"|"tb$tag"|"tp$tag"|"tg$tag") fail 'Choose a distinct host uplink.' ;; esac
[[ $nat == routed || $nat == masquerade ]] || fail 'Choose routed or scoped masquerade explicitly.'
[[ $src =~ ^10\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.([1-9][0-9]{0,2})$ ]] &&
    (( BASH_REMATCH[1] < 256 && BASH_REMATCH[2] < 256 && BASH_REMATCH[3] < 255 )) &&
    [[ $src != "$3" && $src != "$4" ]] || fail 'Use a distinct unused transit proxy address in 10/8.'
[[ ! -e $out && ! -L $out ]] || fail 'Choose a new output directory.'
tmp=$(mktemp -d -- "$(dirname -- "$out")/.tower-tap.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cfg=$tmp/config
"$ci/proxy-link.sh" "$cfg" "${@:2:8}" probe >/dev/null
# proxy-link has rejected extra roles, reserved/site destinations and malformed pins.
declare -A ips=()
while read -r _ _ ip; do ips[$ip]=1; done < "$cfg/reviewed-hosts.txt"
join() { local IFS=,; printf '%s' "$*"; }
pins=$(join "${!ips[@]}")
suffix=${tag:0:2}:${tag:2:2}:${tag:4:2}:${tag:6:2}
host_mac=02:03:$suffix
proxy_mac=02:04:$suffix
table=tap_$tag
# Ethernet hooks are attached only to the down, unattached trial device.
# The inet chains leave unrelated interfaces and host traffic to existing policy.
cat > "$cfg/host-tap.nft" <<NFT
create table netdev $table
add chain netdev $table from_proxy { type filter hook ingress device "$tap" priority -500; policy drop; }
add rule netdev $table from_proxy ether saddr $proxy_mac ether daddr $host_mac ether type ip ip hdrlength 5 ip frag-off & 0x3fff == 0 ip saddr $src ip daddr { $pins } tcp dport 443 counter accept
add rule netdev $table from_proxy counter drop
add chain netdev $table to_proxy { type filter hook egress device "$tap" priority 500; policy drop; }
add rule netdev $table to_proxy ether saddr $host_mac ether daddr $proxy_mac ether type ip ip hdrlength 5 ip frag-off & 0x3fff == 0 ip saddr { $pins } ip daddr $src tcp sport 443 counter accept
add rule netdev $table to_proxy counter drop
create table inet $table
add set inet $table pins { type ipv4_addr; }
add element inet $table pins { $pins }
add chain inet $table host_in { type filter hook input priority -150; policy accept; }
add rule inet $table host_in iifname "$tap" counter drop
add chain inet $table host_out { type filter hook output priority -150; policy accept; }
add rule inet $table host_out oifname "$tap" counter drop
add chain inet $table transit { type filter hook forward priority -150; policy accept; }
add rule inet $table transit iifname "$tap" oifname "$host_if" ip saddr $src ip daddr @pins tcp dport 443 ct original ip saddr $src ct original proto-dst 443 ct direction original ct state new tcp flags & (fin|syn|rst|ack) == syn counter accept
add rule inet $table transit iifname "$tap" oifname "$host_if" ip saddr $src ip daddr @pins tcp dport 443 ct direction original ct state established counter accept
add rule inet $table transit iifname "$host_if" oifname "$tap" ip saddr @pins ip daddr $src tcp sport 443 ct original ip saddr $src ct original ip daddr @pins ct original proto-dst 443 ct direction reply ct state established counter accept
add rule inet $table transit iifname "$tap" counter drop
add rule inet $table transit oifname "$tap" counter drop
NFT
if [[ $nat == masquerade ]]; then
    cat >> "$cfg/host-tap.nft" <<NFT
add chain inet $table translate { type nat hook postrouting priority srcnat; policy accept; }
add rule inet $table translate iifname "$tap" oifname "$host_if" ip saddr $src ip daddr @pins tcp dport 443 ct direction original ct state new counter masquerade
NFT
fi
# Remove these tables as a single transaction only after disconnecting the peer.
printf 'delete table inet %s\ndelete table netdev %s\n' "$table" "$table" > "$cfg/retire-host-tables.nft"
cat > "$cfg/probe-fixed.sh" <<PROBE
#!/usr/bin/env bash
set -euo pipefail
[[ \$# == 1 && \$1 == --probe ]] || { echo 'Requires --probe inside the reviewed trial guest.' >&2; exit 2; }
for host in github.com api.github.com codeload.github.com results-receiver.actions.githubusercontent.com; do
    result=\$(env -i PATH=/usr/bin:/bin LC_ALL=C curl -q --silent --head --ipv4 --proto '=https' \\
        --proxy 'http://$4:$5' --noproxy '' --connect-timeout 4 --max-time 12 --max-redirs 0 \\
        --output /dev/null --write-out '%{http_connect} %{ssl_verify_result} %{http_code}' "https://\$host/") ||
        { echo "FAIL transport \$host" >&2; exit 1; }
    [[ \$result =~ ^200\\ 0\\ ([23][0-9][0-9]|401|403|404|405)\$ ]] ||
        { echo "FAIL HTTP or TLS \$host" >&2; exit 1; }
    printf 'PASS host=%s CONNECT=200 TLS=verified HTTP=%s\\n' "\$host" "\${BASH_REMATCH[1]}"
done
PROBE
chmod 700 "$cfg/probe-fixed.sh"
mv -nT -- "$cfg" "$out"
[[ ! -e $cfg ]] || fail 'Output directory appeared during render.'
printf 'Rendered inactive host boundary: tap=%s host_mac=%s proxy_mac=%s mode=%s\n' "$tap" "$host_mac" "$proxy_mac" "$nat"
