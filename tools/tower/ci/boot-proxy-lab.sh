#!/usr/bin/env bash
# Diskless TCG only. The emulator is an ordinary child with no network backend.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
fail() { printf 'HOLD %s\n' "$*" >&2; exit 2; }
[[ $EUID != 0 && $# == 5 && ( $1 == --run || $1 == --test ) ]] || fail 'Usage as non-root: boot-proxy-lab.sh --run|--test KERNEL KERNEL_SHA256 INITRD INITRD_SHA256'
[[ $3 =~ ^[0-9a-f]{64}$ && $5 =~ ^[0-9a-f]{64}$ && -f $2 && -f $4 ]] || fail 'Require two regular files and reviewed SHA-256 values.'
for cmd in qemu-system-x86_64 setpriv timeout sha256sum setsid; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
kernel=$(realpath -e -- "$2")
initrd=$(realpath -e -- "$4")
st=$(mktemp -d)
child=
cleanup() {
    if [[ -n $child ]]; then
        # This shell owns the process group created by setsid. timeout also
        # bounds the entire run if the supervisor is abruptly terminated.
        kill -TERM -- "-$child" 2>/dev/null || :
        wait "$child" 2>/dev/null || :
    fi
    rm -rf -- "$st"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
cp -- "$kernel" "$st/kernel"
cp -- "$initrd" "$st/initrd"
cd "$st"
printf '%s  kernel\n%s  initrd\n' "$3" "$5" | sha256sum --status -c - || fail 'Media digest mismatch.'
nonce=$(cat /proc/sys/kernel/random/uuid)
mode=${1#--}
# No disks, shares, management socket, forwarded ports, PCI passthrough or KVM.
setsid timeout --foreground -k 4 420 setpriv --no-new-privs --pdeathsig KILL env -i PATH="$PATH" LC_ALL=C HOME="$st" \
    qemu-system-x86_64 -name "proxy-lab-$nonce" -machine pc,accel=tcg -cpu max -smp 2 -m 1024 \
    -no-user-config -nodefaults -no-reboot -nic none -display none -monitor none -serial stdio \
    -kernel "$st/kernel" -initrd "$st/initrd" -append "console=ttyS0 rdinit=/init quiet panic=-1 tower_ci_lab=1 labmode=$mode labnonce=$nonce" > serial 2>&1 &
child=$!
rc=0; wait "$child" || rc=$?
child=
tr -d '\r' < serial > receipt
if (( rc != 0 )) || [[ $(grep -Fxc "LAB_RESULT $nonce $mode 0" receipt || :) != 1 ]]; then
    tail -20 receipt >&2
    fail "Missing successful guest receipt (emulator exit $rc)."
fi
grep -E '^(PASS |COMPLETE |LAB_RESULT )' receipt
