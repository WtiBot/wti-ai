# Sourced only by the disposable namespace fixture after its isolation checks.
routed_setup() {
    tap=tu$tag
    src=10.50.0.2
    hostmac=02:03:aa:bb:cc:dd
    peermac=02:04:aa:bb:cc:dd
    ip tuntap add dev "$tap" mode tap
    nft -f cfg/host-tap.nft
    ip tuntap del dev "$tap" mode tap
    nft -f cfg/retire-host-tables.nft
    echo 'PASS guards attach atomically to a down, unattached kernel tap and retire by exact table'
    ip link add outside type veth peer name source netns origin
    ip link set outside up
    ip addr add 11.22.33.1/24 dev outside
    ip -n origin link set source up
    ip -n origin addr add 11.22.33.2/24 dev source
    if [[ $mode == --routed ]]; then ip -n origin route add "$src/32" via 11.22.33.1; fi
    ip link add "$tap" type veth peer name uplink netns proxy
    ip link set "$tap" address "$hostmac"
    ip -n proxy link set uplink address "$peermac"
    # This sysctl belongs to the new empty test namespace only.
    echo 1 > /proc/sys/net/ipv4/ip_forward
    nft add table inet untouched
    nft -f cfg/host-tap.nft
    if nft -f cfg/host-tap.nft 2>/dev/null; then exit 1; fi
    ip addr add 10.50.0.1/32 dev "$tap"
    ip link set "$tap" up
    ip route add "$src/32" dev "$tap"
    ip neigh replace "$src" lladdr "$peermac" nud permanent dev "$tap"
    ip -n proxy addr add "$src/32" dev uplink
    ip -n proxy link set uplink up
    ip -n proxy route add 10.50.0.1/32 dev uplink
    ip -n proxy route add default via 10.50.0.1
    ip -n proxy neigh replace 10.50.0.1 lladdr "$hostmac" nud permanent dev uplink
    for addr in 10.88.0.7 100.64.8.9 169.254.169.254; do ip route add "$addr/32" via 11.22.33.2; done
    ip addr add fd42::2/64 dev "$tap" nodad
    ip -n proxy addr add fd42::1/64 dev uplink nodad
    ip -n proxy -6 neigh replace fd42::2 lladdr "$hostmac" nud permanent dev uplink
}
tap_drops() {
    nft list chain "$1" "tap_$tag" "$2" | awk '/counter packets/ && /drop/ {for(i=1;i<=NF;i++)if($i=="packets") n+=$(i+1)} END{print n+0}'
}
routed_verify() {
    local addr got before
    # No proxy-local firewall yet. Confirm every denied service exists.
    for addr in "${blocked[@]}" 11.22.33.10; do
        [[ $(ip netns exec origin "${curl_cmd[@]}" --noproxy '*' "http://$addr:443/ok") == SYNTHETIC-ORIGIN ]]
    done
    busybox httpd -f -p 10.50.0.1:443 -h "$st/web" &
    pids+=("$!")
    ip netns exec proxy busybox httpd -f -p "$src:443" -h "$st/web" &
    pids+=("$!")
    sleep 0.2
    [[ $("${curl_cmd[@]}" --noproxy '*' http://10.50.0.1:443/ok) == SYNTHETIC-ORIGIN ]]
    [[ $(ip netns exec proxy "${curl_cmd[@]}" --noproxy '*' "http://$src:443/ok") == SYNTHETIC-ORIGIN ]]
    while read -r _ _ addr; do
        got=$(ip netns exec proxy "${curl_cmd[@]}" --noproxy '*' "http://$addr:443/ok")
        [[ $got == SYNTHETIC-ORIGIN ]]
    done < pins
    if [[ $mode == --masquerade ]]; then
        nft list chain inet "tap_$tag" translate | grep -Eq 'counter packets [1-9][0-9]* bytes [0-9]+ masquerade'
    elif nft list chain inet "tap_$tag" translate 2>/dev/null; then exit 1; fi
    deny_probe() {
        if ip netns exec "$1" curl -q --silent --noproxy '*' --max-time 0.7 "${@:2}" >/dev/null; then exit 1; fi
    }
    for addr in "${blocked[@]}" 10.50.0.1 '[fd42::2]'; do
        before=$(tap_drops netdev from_proxy)
        deny_probe proxy "http://$addr:443/ok"
        (( $(tap_drops netdev from_proxy) > before ))
    done
    before=$(tap_drops netdev from_proxy)
    deny_probe proxy 'http://11.22.33.10:53/ok'
    (( $(tap_drops netdev from_proxy) > before ))
    before=$(tap_drops netdev from_proxy)
    ip netns exec proxy bash -c 'echo query >/dev/udp/11.22.33.10/53'
    (( $(tap_drops netdev from_proxy) > before ))
    # A second assigned source and a wrong MAC must each be blocked at the external edge.
    ip -n proxy addr add 10.50.0.3/32 dev uplink
    before=$(tap_drops netdev from_proxy)
    deny_probe proxy --interface 10.50.0.3 'http://11.22.33.10:443/ok'
    (( $(tap_drops netdev from_proxy) > before ))
    ip -n proxy link set uplink address 02:04:01:02:03:04
    ip -n proxy neigh replace 10.50.0.1 lladdr "$hostmac" nud permanent dev uplink
    before=$(tap_drops netdev from_proxy)
    deny_probe proxy 'http://11.22.33.10:443/ok'
    (( $(tap_drops netdev from_proxy) > before ))
    ip -n proxy link set uplink address "$peermac"
    ip -n proxy neigh replace 10.50.0.1 lladdr "$hostmac" nud permanent dev uplink
    ip -n proxy addr del 10.50.0.3/32 dev uplink
    before=$(tap_drops inet transit)
    if [[ $mode == --masquerade ]]; then ip -n origin route add "$src/32" via 11.22.33.1; fi
    deny_probe origin --interface 11.22.33.10 "http://$src:443/ok"
    (( $(tap_drops inet transit) > before ))
    if [[ $mode == --masquerade ]]; then ip -n origin route del "$src/32" via 11.22.33.1; fi
    # Even an approved pin that becomes locally routed must not reach a host listener.
    ip addr add 11.22.33.10/32 dev lo
    before=$(tap_drops inet host_in)
    deny_probe proxy 'http://11.22.33.10:443/ok'
    (( $(tap_drops inet host_in) > before ))
    ip addr del 11.22.33.10/32 dev lo
    # A policy-route change to any interface other than the selected uplink is denied.
    ip link add spare type dummy
    ip link set spare up
    ip route add 11.22.33.10/32 dev spare
    before=$(tap_drops inet transit)
    deny_probe proxy 'http://11.22.33.10:443/ok'
    (( $(tap_drops inet transit) > before ))
    ip link del spare
    echo "PASS ${mode#--} external forward/reply, unsolicited reverse, source binding, host/site/IPv6/DNS denials with proxy firewall absent"
}
routed_retire() {
    ip link set "$tap" down
    # The peer is disconnected before releasing either guard.
    ip link del "$tap"
    nft -f cfg/retire-host-tables.nft
    if nft list table inet "tap_$tag" 2>/dev/null || nft list table netdev "tap_$tag" 2>/dev/null; then exit 1; fi
    nft list table inet untouched >/dev/null
    nft list table bridge "trial_$tag" >/dev/null
    [[ $(cat /proc/sys/net/ipv4/ip_forward) == 1 ]]
    echo 'PASS exact tap retirement, unrelated tables/forwarding preserved, plaintext origin refused by TLS probe'
}

probe_contract() (
    # Run only after the real-curl failure test, inside the fixture's private
    # mount namespace. Keep production curl lookup and CA validation unchanged.
    local binary
    binary=$(command -v curl)
    cat > "$st/curl-double" <<'DOUBLE'
#!/usr/bin/env bash
set -eu
[[ ! -v HOME && ! -v HTTPS_PROXY && ! -v ALL_PROXY && ! -v NETRC ]]
expected=(-q --silent --head --ipv4 --proto '=https' --proxy http://10.44.55.2:3128 --noproxy ''
    --connect-timeout 4 --max-time 12 --max-redirs 0 --output /dev/null
    --write-out '%{http_connect} %{ssl_verify_result} %{http_code}')
for arg in "${expected[@]}"; do [[ $1 == "$arg" ]]; shift; done
[[ $# == 1 ]]
case "$1" in
    https://github.com/) echo '200 0 200' ;;
    https://api.github.com/) echo '200 0 200' ;;
    https://codeload.github.com/) echo '200 0 301' ;;
    https://results-receiver.actions.githubusercontent.com/) echo '200 0 404' ;;
    *) exit 2 ;;
esac
DOUBLE
    chmod 0755 "$st/curl-double"
    mount --bind "$st/curl-double" "$binary"
    trap 'umount "$binary"' EXIT
    HOME=/fixture HTTPS_PROXY=unused ALL_PROXY=unused NETRC=/fixture bash cfg/probe-fixed.sh --probe >report
    cat > expected <<'RECEIPTS'
PASS host=github.com CONNECT=200 TLS=verified HTTP=200
PASS host=api.github.com CONNECT=200 TLS=verified HTTP=200
PASS host=codeload.github.com CONNECT=200 TLS=verified HTTP=301
PASS host=results-receiver.actions.githubusercontent.com CONNECT=200 TLS=verified HTTP=404
RECEIPTS
    cmp expected report
    echo 'PASS synthetic curl contract, four bounded HTTPS requests, clean environment and sanitized statuses'
)
