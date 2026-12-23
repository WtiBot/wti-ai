#!/bin/bash
# PID 1 in a reviewed, diskless appliance; never invoke as an installer.
set -eu
[[ $$ == 1 && $EUID == 0 ]] || exit 2
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
/bin/busybox --install -s /bin
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t tmpfs tmpfs /run
nonce=
for opt in $(cat /proc/cmdline); do case $opt in streamnonce=*) nonce=${opt#*=};; esac; done
[[ $nonce =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || { busybox poweroff -f; exit 2; }
phase=devices
finish() {
    rc=$?
    echo "STREAM_RESULT $nonce $phase $rc"
    busybox poweroff -f
}
trap finish EXIT
modprobe virtio_pci
ip link set lo up
[[ $(ip -o link show | wc -l) == 1 && -z $(ip -4 route show default) && -z $(ip -6 route show default) ]]
roles=(checkout api action results)
hosts=(github.com api.github.com codeload.github.com results-receiver.actions.githubusercontent.com)
for ((try=0;try<50;try++)); do
    ports=(/sys/class/virtio-ports/*/name)
    [[ ${#ports[@]} == 4 ]] && break
    sleep 0.1
done
[[ ${#ports[@]} == 4 ]]
echo "STREAM_BOUNDARY $nonce nics=0 channels=4 default_routes=0"
for spec in "-4 192.0.2.1" "-6 2001:db8::1"; do
    read -r family destination <<< "$spec"
    if ip "$family" route get "$destination" >/dev/null 2>/dev/null; then exit 1; fi
done
echo "STREAM_DENY $nonce IPv4=no_route IPv6=no_route"
for i in "${!roles[@]}"; do
    role=${roles[i]} host=${hosts[i]}
    phase=$role
    found=()
    for name in "${ports[@]}"; do
        if [[ $(<"$name") == "fixed.$role" ]]; then
            path=${name%/name}; found+=("/dev/${path##*/}")
        fi
    done
    [[ ${#found[@]} == 1 && -c ${found[0]} ]]
    # The host connects to this role's one prevalidated IPv4:443 and acknowledges.
    exec 9<>"${found[0]}"
    printf 'OPEN\n' >&9
    IFS= read -r -t 12 reply <&9 && [[ $reply == READY ]] || exit 1
    exec 9>&-
    # Loopback exists only inside this NIC-free VM. The guest owns the TLS client.
    port=$((18440+i))
    busybox nc -l -p "$port" -e /bin/busybox nc -f "${found[0]}" &
    relay=$!
    ready=0
    for ((try=0;try<40;try++)); do
        if ss -lnt | grep -Eq ":$port[[:space:]]"; then ready=1; break; fi
        sleep 0.05
    done
    [[ $ready == 1 ]]
    status=$(env -i PATH=/usr/bin:/bin LC_ALL=C curl -q --silent --head --ipv4 --proto '=https' --noproxy '*' \
        --cacert /etc/fixed-stage/mozilla.pem --connect-to "$host:443:127.0.0.1:$port" \
        --connect-timeout 5 --max-time 12 --max-redirs 0 --output /dev/null \
        --write-out '%{ssl_verify_result} %{http_code}' "https://$host/") || exit 1
    [[ $status =~ ^0\ ([23][0-9][0-9]|401|403|404|405)$ ]] || exit 1
    printf 'STREAM_TLS %s %s verified %s\n' "$nonce" "$role" "${BASH_REMATCH[1]}"
    kill "$relay" 2>/dev/null || :
    wait "$relay" 2>/dev/null || :
done
phase=complete
