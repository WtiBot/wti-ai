#!/bin/bash
# Offline acceptance through the owner entry point. All network tools and QEMU
# below are fixture doubles in a network-empty unprivileged namespace.
set -euo pipefail
[[ $EUID != 0 && $# == 1 ]] || { echo 'Usage as ordinary user: test-four-streams-local.sh LOCAL_V1.run' >&2; exit 2; }
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
media=$(realpath -e -- "$1")
lab=$(mktemp -d)
trap 'rm -rf -- "$lab"' EXIT
mkdir "$lab/bin" "$lab/log"
cat >"$lab/bin/systemctl" <<'EOF'
#!/bin/bash
[[ $1 == --user && $2 == show && $3 == four-streams-*.service ]] || exit 71
echo not-found
exit 4
EOF
cat >"$lab/bin/systemd-run" <<'EOF'
#!/bin/bash
set -eu
opts=" $* "
for flag in '--user' '--wait' '--collect' 'KillMode=control-group' 'RuntimeMaxSec=160' 'NoNewPrivileges=yes' 'RuntimeDirectoryMode=0700'; do [[ $opts == *" $flag "* ]]; done
while [[ $1 != -- ]]; do case $1 in --unit=*) unit=${1#--unit=};; esac; shift; done
shift
export INVOCATION_ID=abababababababababababababababab RUNTIME_DIRECTORY=/tmp/${unit%.service}
mkdir -m 700 -- "$RUNTIME_DIRECTORY"
trap 'rm -rf -- "$RUNTIME_DIRECTORY"' EXIT
"$@"
EOF
cat >"$lab/bin/getent" <<'EOF'
#!/bin/bash
set -eu
[[ $# == 2 && $1 == ahostsv4 ]]
case "$2" in
 github.com.) n=1;; api.github.com.) n=2;; codeload.github.com.) n=3;; results-receiver.actions.githubusercontent.com.) n=4;; *) exit 3;;
esac
# A second lookup would represent drift during this run and must never occur.
( set -C; : > "/audit/asked-$n" ) || exit 4
last=$((10+n))
case "$CASE" in next-run) last=$((30+n));; esac
echo "11.22.33.$last STREAM fixture"
echo "11.22.33.$last DGRAM"
if [[ $n == 1 ]]; then
 case "$CASE" in
 mixed) echo '192.168.25.7 STREAM fixture';;
 malformed) echo '999.1.2.3 STREAM fixture';;
 empty) exit 2;;
 *) echo '11.22.33.77 STREAM fixture';;
 esac
fi
EOF
cat >"$lab/bin/ip" <<'EOF'
#!/bin/bash
set -eu
case "$*" in
 '-4 -j route show table all') echo '[{"scope":"link","dst":"192.168.25.0/24"}]';;
 '-4 -j route show default') echo '[{"dev":"phy","gateway":"192.168.25.1"}]';;
 '-4 -j route get '*)
 dev=phy
 if [[ $CASE == misroute && ${!#} == 11.22.33.77 ]]; then dev=wrong; fi
 printf '[{"dst":"%s","dev":"%s","gateway":"192.168.25.1"}]\n' "${!#}" "$dev";;
 *) exit 5;;
esac
EOF
cat >"$lab/bin/qemu-system-x86_64" <<'EOF'
#!/bin/bash
set -eu
args=" $* "; id=${args##*streamnonce=}; id=${id% }
[[ $args == *' -nic none '* && $args == *' -monitor none '* && $args != *' -netdev '* && $args != *' -drive '* ]]
cp cfg/reviewed-hosts.txt /audit/frozen
echo "STREAM_BOUNDARY $id nics=0 channels=4 default_routes=0"
echo "STREAM_DENY $id IPv4=no_route IPv6=no_route"
for role in checkout api action results; do
 [[ $args == *"name=fixed.$role "* && -p $role.out && -p $role.in ]]
 # A rejected handshake guarantees the real relay issues no TCP connect.
 printf 'DENY\n' >"$role.out"
 echo "STREAM_TLS $id $role verified 200"
done
[[ ! -f /audit/fail-emulator ]] || exit 19
echo "STREAM_RESULT $id complete 0"
EOF
chmod +x "$lab"/bin/*
# A sparse, same-length fixture exercises authentication without making a new payload.
truncate -s 213822593 "$lab/sparse.input"
printf 'invalid media\n' > "$lab/invalid.run"
for scenario in first-run next-run mixed malformed empty misroute wan extra invalid-cidr emulator invalid-media wrong-digest; do
 audit="$lab/log/$scenario"; mkdir "$audit"
 pkg=$media; wan=11.22.33.99; extra=()
 case "$scenario" in
 wan) wan=11.22.33.11;; extra) extra=(11.22.33.77/32);; invalid-cidr) extra=(11.22.33.77/24);;
 emulator) touch "$audit/fail-emulator";; invalid-media) pkg=$lab/invalid.run;; wrong-digest) pkg=$lab/sparse.input;;
 esac
 rc=0
 unshare -U --map-current-user -n bwrap --unshare-pid --die-with-parent --new-session \
  --uid "$(id -u)" --gid "$(id -g)" --clearenv --setenv CASE "$scenario" --setenv XDG_RUNTIME_DIR /tmp \
  --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --ro-bind /etc/alternatives /etc/alternatives --ro-bind "$lab/bin" /usr/sbin --dir /sys/class/net/phy/device \
  --ro-bind "$src" /src --ro-bind "$pkg" /v1.run --bind "$audit" /audit --proc /proc --dev /dev --tmpfs /tmp \
  -- /bin/bash -c 'r=0; bash /src/four-streams-local.sh /v1.run --run "$@" || r=$?; [[ -z $(ls -A /tmp) ]] || exit 73; exit "$r"' \
  probe "$wan" "${extra[@]}" >"$audit/result" 2>&1 || rc=$?
 case "$scenario" in
 first-run|next-run)
  [[ $rc == 0 && $(wc -l <"$audit/frozen") == 4 && $(grep -c '^PIN ' "$audit/result") == 4 ]]
  [[ $(grep -c '^PASS .*TLS=verified' "$audit/result") == 4 ]]
  octet=11; [[ $scenario == first-run ]] || octet=31
  grep -Fxq "checkout github.com 11.22.33.$octet" "$audit/frozen"
  for n in 1 2 3 4; do [[ -f $audit/asked-$n ]]; done;;
 emulator) [[ $rc == 2 && -f $audit/frozen ]]; grep -Fq 'Emulator failed' "$audit/result";;
 wrong-digest) [[ $rc == 2 && ! -f $audit/asked-1 ]]; grep -Fq "package digest mismatch" "$audit/result";;
 invalid-media) [[ $rc == 2 && ! -f $audit/asked-1 ]]; grep -Fq 'package type or size' "$audit/result";;
 *) [[ $rc == 2 && ! -f $audit/frozen ]];;
 esac
 if [[ $scenario != invalid-media && $scenario != wrong-digest ]]; then grep -Eq '^RETIRED .*unit_absent=1 directory_absent=1' "$audit/result"; fi
 printf 'PASS %s exit=%s private staging retired\n' "$scenario" "$rc"
done
