#!/usr/bin/env bash
# Invoked by the zero-NIC TCG init. --run exercises the actual kernel operations.
set -Eeuo pipefail
trap 'printf "FAIL test line %s rc=%s\n" "$LINENO" "$?" >&2' ERR
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
grep -qw tower_ci_lab=1 /proc/cmdline
[[ $EUID == 0 && $(ip -o link show | wc -l) == 1 && -z $(ip netns list) ]]
here=$(cd -- "$(dirname -- "$0")" && pwd)
run=$here/proxy-lab-run.sh
st=$(mktemp -d /run/lifecycle.XXXXXXXX)
# Preserve a separate paused emulator and unaddressed bridge across every run.
qemu-system-x86_64 -name unrelated-manual -machine none,accel=tcg -S -m 32 -nodefaults -nic none -display none -monitor none -serial none >"$st/original.log" 2>&1 &
original=$!
trap 'kill "$original" 2>/dev/null || :; wait "$original" 2>/dev/null || :' EXIT
ip link add keep0 type bridge
nft add table inet unrelated
# Test setup only: the zero-NIC emulated parent mirrors an already forwarding host.
echo 1 > /proc/sys/net/ipv4/ip_forward
sleep 0.2
kill -0 "$original" || { cat "$st/original.log"; exit 1; }
snapshot() {
    ip -o link show
    ip -4 route show table all
    ip -6 route show table all
    nft -s list ruleset
    ip netns list
    awk '/ - nsfs / {print}' /proc/self/mountinfo
    cat /proc/sys/net/ipv4/ip_forward
    if ! kill -0 "$original" 2>/dev/null; then cat "$st/original.log" >&2; return 1; fi
    awk '{print $1,$22}' "/proc/$original/stat"
}
snapshot > "$st/before"
retired() {
    local id path
    snapshot > "$st/after"
    cmp "$st/before" "$st/after"
    if [[ -n ${1:-} ]]; then
        local ids
        ids=$(awk '/^(OWNER|ENDPOINT) / {print $3}' "$1")
        if [[ -n $ids ]]; then
            local live
            live=$(for path in /proc/[0-9]*/ns/net; do readlink "$path" || :; done)
            while read -r id; do
                if grep -Fxq "$id" <<<"$live"; then echo "Namespace still in use: $id"; exit 1; fi
            done <<<"$ids"
        fi
    fi
}
# Give preflight an actual extra interface. It must hold before a controller exists.
ip link add unapproved type dummy
rc=0; "$run" --run >"$st/refuse" 2>&1 || rc=$?
[[ $rc == 2 ]]
grep -Fq 'unknown interface' "$st/refuse"
if grep -Eq '^(STAGE|OWNER) ' "$st/refuse"; then exit 1; fi
ip link del unapproved
retired
echo 'PASS preflight before resource creation'
for stage in preflight names links bridge-guard host-guard proxy-guard forward services probe; do
    for action in fail term; do
        rc=0; "$run" --inject "$action" "$stage" >"$st/log" 2>&1 || rc=$?
        expected=71; [[ $action != term ]] || expected=143
        if [[ $rc != "$expected" ]] || ! grep -Fxq "STAGE $stage" "$st/log"; then cat "$st/log"; exit 1; fi
        if grep -q '^COMPLETE ' "$st/log"; then exit 1; fi
        retired "$st/log"
    done
    echo "PASS rollback stage=$stage failure+TERM"
done
# Kill the supervisor externally while Squid and the origin are running. The
# --kill-child ownership guard must also work without any shell EXIT trap.
"$run" --inject hold services >"$st/hold" 2>&1 &
supervisor=$!
for ((i=0;i<300;i++)); do
    if grep -Fxq 'STAGE services' "$st/hold"; then break; fi
    kill -0 "$supervisor" || { cat "$st/hold"; exit 1; }
    sleep 0.1
done
grep -Fxq 'STAGE services' "$st/hold"
kill -KILL "$supervisor"
rc=0; wait "$supervisor" 2>/dev/null || rc=$?
[[ $rc == 137 ]]
sleep 0.3
retired "$st/hold"
echo 'PASS supervisor KILL with active endpoints'
"$run" --run >"$st/success" 2>&1 || { cat "$st/success"; exit 1; }
retired "$st/success"
for role in checkout api action results; do grep -Fxq "PASS tunnel=$role" "$st/success"; done
[[ $(grep -c '^PASS tunnel=' "$st/success") == 4 ]]
grep -E '^COMPLETE [0-9a-f]{8}$' "$st/success"
echo 'PASS four synthetic origin responses, unrelated emulator/bridge/filter/forwarding preserved'
