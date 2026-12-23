#!/usr/bin/env bash
# Stage and retire the exact proxy userspace without root, a tap, or Internet.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
fail() { printf 'STOP %s\n' "$*" >&2; exit 2; }
[[ $EUID != 0 && $# == 13 ]] || fail 'Usage (non-root): proxy-stage-rehearsal.sh TAR SHA256 TAG GUEST_IP PROXY_IP PORT PEER_IF PROXY_UPLINK PINS SITE_CIDRS HOST_UPLINK TRANSIT_IP routed|masquerade'
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
st=$(mktemp -d)
clean() { chmod -R u+rwX -- "$st" && rm -rf -- "$st"; }
trap clean EXIT
cp -- "$1" "$st/media.tar"
"$here/proxy-media.sh" verify "$st/media.tar" "$2"
"$here/routed-tap.sh" "$st/plan" "${@:3}"
cd "$st"
mkdir packages root
tar -xf media.tar -C packages --no-same-owner --no-same-permissions
# The extractor sees only distro utilities, verified debs and its writable root.
# No host paths are present when executing package binaries.
jail=(unshare -Urn bwrap --unshare-pid --unshare-ipc --unshare-uts --die-with-parent --new-session --clearenv --setenv PATH /usr/sbin:/usr/bin:/sbin:/bin --setenv LC_ALL C)
"${jail[@]}" --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --ro-bind "$st/packages/debs" /packages --bind "$st/root" /out --dev /dev --tmpfs /tmp -- /bin/bash -euo pipefail -c '
    cd /out
    mkdir -p usr/{bin,lib,lib64,sbin}
    for dir in bin lib lib64 sbin; do ln -s "usr/$dir" "$dir"; done
    for f in /packages/*.deb; do dpkg-deb --fsys-tarfile "$f" | tar --no-overwrite-dir --no-same-owner -xf -; done'
mkdir -p root/{dev,proc,tmp,run,etc/squid,var/log/squid}
cp -- plan/squid.conf plan/tower-*.hosts root/etc/squid/
# Package maintainer scripts are never executed. Supply private lookup records
# that a fresh Ubuntu guest normally gets from base-passwd.
printf 'root:x:0:0:root:/root:/bin/false\nproxy:x:13:13:proxy:/nonexistent:/bin/false\nnobody:x:65534:65534:nobody:/nonexistent:/bin/false\n' > root/etc/passwd
printf 'root:x:0:\nproxy:x:13:\nnogroup:x:65534:\n' > root/etc/group
run=("${jail[@]}" --ro-bind "$st/root" / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run --tmpfs /var/log/squid --)
"${run[@]}" /usr/sbin/squid -v > version
grep -m1 '^Squid Cache: Version ' version
if ! "${run[@]}" /usr/sbin/squid -k parse -f /etc/squid/squid.conf >parse.log 2>&1; then
    tail -n 12 parse.log >&2
    fail 'Noble Squid rejected the rendered configuration.'
fi
"${run[@]}" /usr/bin/curl --version | head -n 1
cd /
clean
trap - EXIT
[[ ! -e $st ]] || fail 'Staging directory remains.'
echo 'PASS offline proxy userspace, exact Squid configuration parsed, private root retired'
