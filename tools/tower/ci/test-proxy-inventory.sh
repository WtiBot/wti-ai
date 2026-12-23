#!/usr/bin/env bash
# Unprivileged, isolated fixture. Every network/inventory response is synthetic.
set -euo pipefail
[[ $EUID != 0 ]]
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
st=$(mktemp -d)
trap 'rm -rf -- "$st"' EXIT
mkdir "$st/cmd"
cat > "$st/pins" <<'PINS'
checkout github.com 11.22.33.10
api api.github.com 11.22.33.11
action codeload.github.com 11.22.33.12
results results-receiver.actions.githubusercontent.com 11.22.33.13
PINS
echo 11.22.33.99/32 > "$st/site"
echo 1 > "$st/forward"
echo 0 > "$st/no-forward"
echo fixture-boot > "$st/boot"
cat > "$st/cmd/mock" <<'MOCK'
#!/bin/bash
set -eu
scenario=$(cat /case/scenario)
case ${0##*/} in
nft)
  if [[ $scenario == flowtable ]]; then echo '{"nftables":[{"flowtable":{}}]}'
  elif [[ $scenario == drift ]]; then echo '{"nftables":[{"table":{"name":"changed"}}]}'
  else echo '{"nftables":[]}'; fi ;;
iptables-legacy-save|ip6tables-legacy-save)
  if [[ $scenario == legacy ]]; then echo '-A INPUT -j DROP'; fi ;;
ufw) if [[ $scenario == ufw ]]; then echo 'Status: active'; else echo 'Status: inactive'; fi ;;
bpftool) if [[ $scenario == bpf ]]; then echo '[{"xdp":[{}]}]'; else echo '[{"xdp":[],"tc":[]}]'; fi ;;
ethtool) echo 'l2-fwd-offload: off [fixed]'; if [[ $scenario == offload ]]; then echo 'hw-tc-offload: on'; else echo 'hw-tc-offload: off'; fi ;;
tc) echo '[]' ;;
ip)
  case "$*" in
    *'rule show') if [[ $scenario == rules ]]; then echo '[{"table":"other","priority":99}]'; else echo '[{"table":"local","priority":0}]'; fi ;;
    *'route get '*) echo '[{"dev":"fixture","gateway":"10.2.0.1"}]' ;;
    'tuntap show') : ;;
    *) echo '[]' ;;
  esac ;;
bridge) echo '[]' ;;
getent) awk -v host="$2" '$2==host {print $3,"STREAM",host}' /case/pins ;;
virsh|ss) : ;;
*) exit 99 ;;
esac
MOCK
chmod +x "$st/cmd/mock"
for tool in nft iptables-legacy-save ip6tables-legacy-save ufw bpftool ethtool tc ip bridge getent virsh ss; do ln "$st/cmd/mock" "$st/cmd/$tool"; done
run() {
    unshare -Urn bwrap --unshare-pid --die-with-parent --new-session --ro-bind /usr /usr --symlink usr/lib /lib \
        --symlink usr/lib64 /lib64 --symlink usr/bin /bin --ro-bind /etc/alternatives /etc/alternatives --dev /dev --proc /proc --tmpfs /tmp \
        --ro-bind "$st/forward" /proc/sys/net/ipv4/ip_forward --ro-bind "$st/no-forward" /proc/sys/net/ipv6/conf/all/forwarding \
        --ro-bind "$st/boot" /proc/sys/kernel/random/boot_id --dir /sys/class/net/fixture/device \
        --ro-bind "$st/cmd" /usr/sbin --ro-bind "$here" /ci --ro-bind "$st" /case \
        -- /bin/bash /ci/proxy-inventory.sh "$1" fixture /case/pins /case/site 11.22.33.99 "${@:2}"
}
echo baseline > "$st/scenario"
run capture > "$st/report"
digest=$(awk '$1=="REVIEW_SHA256" {print $2}' "$st/report")
[[ $digest =~ ^[0-9a-f]{64}$ ]]
run recheck "$digest" | grep -Fxq "MATCH $digest"
for scenario in legacy ufw bpf flowtable offload rules drift; do
    echo "$scenario" > "$st/scenario"
    if run recheck "$digest" > /dev/null 2>"$st/err"; then exit 1; fi
    grep -q '^STOP ' "$st/err"
    echo "PASS refused $scenario"
done
echo baseline > "$st/scenario"
echo 11.22.33.98/32 > "$st/site"
if run capture > /dev/null 2>"$st/err"; then exit 1; fi
grep -q 'WAN public /32 missing' "$st/err"
echo 'PASS matching review accepted and missing hairpin exclusion refused'
