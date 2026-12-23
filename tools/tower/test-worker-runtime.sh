#!/usr/bin/env bash
# Offline entry-point tests. All fake accounts, units, files and containers live
# in one disposable filesystem/user namespace. Never run fixtures on a host.
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd)
case ${0##*/} in
  test-worker-runtime.sh)
    if [[ ${1:-} != --inside ]]; then
        exec bwrap --unshare-user --unshare-pid --unshare-ipc --die-with-parent --uid 0 --gid 0 --ro-bind / / --dev /dev --proc /proc \
          --tmpfs /tmp --ro-bind "$here" /tmp/fixture-code --tmpfs /etc --ro-bind /etc/alternatives /etc/alternatives --tmpfs /home --tmpfs /var \
          --tmpfs /run --tmpfs /usr/sbin --tmpfs /tmp/state --chdir / \
          /bin/bash /tmp/fixture-code/test-worker-runtime.sh --inside
    fi
    ;;
  *)
    # Mock programs are only valid with the namespace marker on the scratch tmpfs.
    [[ -f /tmp/state/test-namespace ]] || exit 99
    name=${0##*/}
    case "$name" in
      findmnt) echo 'ext4 /dev/fixture' ;;
      dpkg-query) echo 'install ok installed' ;;
      stat)
        if [[ $* == "-fc %T /sys/fs/cgroup" ]]; then echo cgroup2fs; exit; fi
        case "${*: -1}" in
          /home/wti-bot|/home/wti-bot/*) if [[ $2 == %u ]]; then echo 16000; exit; fi ;;
          /home/wti-ci|/home/wti-ci/*) if [[ $2 == %u ]]; then echo 16001; exit; fi ;;
          /run/user/16000) if [[ $2 == '%u:%a' ]]; then echo '16000:700'; exit; fi ;;
        esac
        exec /usr/bin/stat "$@" ;;
      sudo) echo "User ${*: -1} is not allowed to run sudo on fixture."; exit 1 ;;
      passwd)
        [[ $1 == -S ]] || exit 98
        echo "$2 L";;
      useradd)
        u=${*: -1}; shell=
        while (( $# > 1 )); do
            case $1 in
                --shell) shell=$2; shift 2 ;;
                --home-dir) [[ $2 == "/home/$u" ]]; shift 2 ;;
                --create-home|--user-group) shift ;;
                *) exit 98 ;;
            esac
        done
        case $u in wti-bot) n=16000;; wti-ci) n=16001;; *) exit 98;; esac
        echo "useradd $u" >> /tmp/state/writes
        echo "$u:x:$n:$n::/home/$u:$shell" >> /etc/passwd
        echo "$u:x:$n:" >> /etc/group
        mkdir -m 700 "/home/$u" ;;
      usermod)
        [[ ${*: -1} == wti-bot ]]
        while (( $# > 1 )); do
            case "$1" in --add-subuids) f=/etc/subuid;; --add-subgids) f=/etc/subgid;; *) exit 98;; esac
            echo "wti-bot:${2%-*}:65536" >> "$f"; shift 2
        done
        echo subids >> /tmp/state/writes ;;
      runuser) [[ $1 == -u && $2 == wti-ci && $3 == -- ]]; shift 3; exec "$@" ;;
      setpriv) [[ $PWD == / && $1 == --reuid=16000 && $2 == --regid=16000 && $3 == --init-groups ]]; shift 3; exec "$@" ;;
      loginctl)
        case $1 in
          enable-linger) [[ $2 == wti-bot ]]; mkdir -p /var/lib/systemd/linger /run/user/16000; touch /var/lib/systemd/linger/wti-bot; echo linger >> /tmp/state/writes ;;
          show-user) if [[ -e /var/lib/systemd/linger/wti-bot ]]; then echo yes; else echo no; fi ;;
          *) exit 98 ;;
        esac ;;
      systemctl)
        case "$*" in
          'start user@16000.service') echo start-manager >> /tmp/state/writes; touch /tmp/state/manager ;;
          'is-active --quiet user@16000.service') [[ -f /tmp/state/manager ]] ;;
          '--user show --property=Version --value') [[ $HOME == /home/wti-bot && $PWD == / ]]; echo 256 ;;
          '--user is-active --quiet podman.service') [[ -f /tmp/state/api ]] ;;
          *) exit 98 ;;
        esac ;;
      busctl)
        [[ $DBUS_SESSION_BUS_ADDRESS == unix:path=/run/user/16000/bus && $PWD == / && -z ${SSH_AUTH_SOCK:-} ]]
        [[ ! -e /tmp/state/bad-bus ]] || exit 1
        echo 'b true' ;;
      podman)
        [[ $PWD == / && $XDG_RUNTIME_DIR == /run/user/16000 && $HOME == /home/wti-bot && -z ${CONTAINER_HOST:-} ]]
        case $1 in --remote=false) conn=local; shift;; --remote) conn=api; [[ $3 == unix:///run/user/16000/podman/podman.sock ]]; shift 3;; *) exit 98;; esac
        echo "$conn $1" >> /tmp/state/podman
        case $1 in
          info) if [[ -f /tmp/state/bad-manager ]]; then echo 'true v2 cgroupfs'; else echo 'true v2 systemd'; fi ;;
          image) echo "${*: -1}" ;;
          create)
            all=" $* "
            for flag in --network=none --pull=never --http-proxy=false --unsetenv-all --image-volume=ignore --cap-drop=all; do
                [[ $all == *" $flag "* ]] || exit 98
            done
            [[ $all != *' --mount '* && $all != *' --volume '* && $all != *' --privileged '* ]]
            while [[ $1 != --name ]]; do shift; done
            echo "$2" > /tmp/state/name; echo "${4#smoke-id=}" > /tmp/state/label
            printf '%064d\n' 7 > /tmp/state/cid; cat /tmp/state/cid ;;
          container)
            if [[ $2 == exists ]]; then [[ -f /tmp/state/cid && $3 == "$(cat /tmp/state/name)" ]]; exit; fi
            [[ $2 == inspect && $3 == --format ]]
            case $4 in
              *Config.Labels*) echo "$(cat /tmp/state/cid) $(cat /tmp/state/label)" ;;
              *Mounts*) if [[ -f /tmp/state/bad-mount ]]; then echo '1 none false'; else echo '0 none false'; fi ;;
              *ExitCode*) echo 'exited 0' ;;
              *Status*) echo running ;;
              *) exit 98 ;;
            esac ;;
          logs) echo worker-smoke-ready ;;
          start|stop)
            [[ ${*: -1} == "$(cat /tmp/state/cid)" ]]
            [[ $1 != stop || ! -e /tmp/state/bad-stop ]] ;;
          rm) [[ $2 == --force && $3 == "$(cat /tmp/state/cid)" ]]; rm /tmp/state/cid ;;
          *) exit 98 ;;
        esac ;;
      *) echo "Unexpected operation $name" >> /tmp/state/forbidden; exit 98 ;;
    esac
    exit
    ;;
esac

# Refuse a direct --inside invocation outside the ephemeral mount/user namespace.
[[ $EUID == 0 && $(findmnt -n -o FSTYPE --mountpoint /tmp/state) == tmpfs && $here == /tmp/fixture-code ]]
touch /tmp/state/test-namespace /tmp/state/writes /tmp/state/podman /etc/subuid /etc/subgid
echo 'root:x:0:0::/root:/bin/bash' > /etc/passwd
echo 'root:x:0:' > /etc/group
printf '%s\n' ID=ubuntu VERSION_ID=26.10 VERSION_CODENAME=stonking > /etc/os-release
for cmd in findmnt dpkg-query stat sudo passwd useradd usermod runuser setpriv loginctl systemctl busctl podman apt-get curl ufw nft groupmod; do
    ln -s /tmp/fixture-code/test-worker-runtime.sh "/usr/sbin/$cmd"
done
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export SSH_AUTH_SOCK=forbidden CONTAINER_HOST=forbidden
cd /tmp
ssh-keygen -q -t ed25519 -N '' -f /tmp/fixture
stack=(bash /tmp/fixture-code/tower-stack.sh)
diag=(bash /tmp/fixture-code/worker-runtime.sh)
both=(--worker-runtime --ci-ssh-public-key /tmp/fixture.pub --ci-ssh-allow-from 192.0.2.1)
expect() {
    local label=$1 expected=$2 rc=0; shift 2
    "$@" > /tmp/state/output 2>&1 || rc=$?
    if (( rc != expected )); then cat /tmp/state/output >&2; echo "$label: wanted $expected, got $rc" >&2; exit 1; fi
    printf 'PASS %s (exit %s)\n' "$label" "$rc"
}
expect dry-run 0 "${stack[@]}" --dry-run "${both[@]}"
[[ ! -s /tmp/state/writes && ! -s /tmp/state/podman && ! -d /home/wti-ci ]]
expect partial-flags 1 "${stack[@]}" --worker-runtime --ci-ssh-public-key /tmp/fixture.pub
expect host-bits 1 "${stack[@]}" --worker-runtime --ci-ssh-public-key /tmp/fixture.pub --ci-ssh-allow-from 192.0.2.1/24
expect incompatible-mode 1 "${stack[@]}" --check-worker-runtime --apply
expect check-missing-worker 1 "${stack[@]}" --check-worker-runtime
expect clean-apply 0 "${stack[@]}" --apply "${both[@]}"
read -r keytype blob _ < /tmp/fixture.pub
auth=/home/wti-ci/.ssh/authorized_keys
[[ $(cat "$auth") == "from=\"192.0.2.1\",restrict $keytype $blob wti-ci" && $(wc -l < "$auth") == 1 ]]
cp "$auth" /tmp/state/key-before; cp /tmp/state/writes /tmp/state/writes-before
expect rerun 0 "${stack[@]}" --apply "${both[@]}"
cmp /tmp/state/key-before "$auth"; cmp /tmp/state/writes-before /tmp/state/writes
: >/tmp/state/podman
expect audit-api-off 3 "${stack[@]}" --check-worker-runtime
[[ ! -s /tmp/state/podman ]]
touch /tmp/state/api
expect standalone-audit 0 "${diag[@]}" --check wti-bot
grep -Fxq 'api info' /tmp/state/podman
expect account-audit 0 "${stack[@]}" --check-worker-runtime --ci-ssh-public-key /tmp/fixture.pub --ci-ssh-allow-from 192.0.2.1
echo 'users:x:100:wti-ci' >> /etc/group
expect supplementary-group 1 "${stack[@]}" --apply "${both[@]}"
cmp /tmp/state/key-before "$auth"; cmp /tmp/state/writes-before /tmp/state/writes
sed -i '/^users:/d' /etc/group
cp /etc/passwd /tmp/state/passwd-before
sed -i 's@:/home/wti-ci:@:/home/unknown-ci:@' /etc/passwd
expect unknown-home 1 "${stack[@]}" --apply "${both[@]}"
cmp /tmp/state/key-before "$auth"; cmp /tmp/state/writes-before /tmp/state/writes
cp /tmp/state/passwd-before /etc/passwd
printf '%s %s other\n' "$keytype" "$blob" >> "$auth"
cp "$auth" /tmp/state/duplicate
expect unrestricted-duplicate 1 "${stack[@]}" --apply "${both[@]}"
cmp /tmp/state/duplicate "$auth"; cmp /tmp/state/writes-before /tmp/state/writes
printf 'restrict,from="192.0.2.1" %s %s wti-ci\n' "$keytype" "$blob" > "$auth"
cp "$auth" /tmp/state/reordered
expect reordered-restriction 1 "${stack[@]}" --apply "${both[@]}"
expect worker-only 0 "${stack[@]}" --worker-runtime --apply
cmp /tmp/state/reordered "$auth"; cmp /tmp/state/writes-before /tmp/state/writes
touch /tmp/state/bad-manager
expect manager-mismatch 1 "${diag[@]}" --verify-local wti-bot
rm /tmp/state/bad-manager; touch /tmp/state/bad-bus
expect bus-failure 1 "${stack[@]}" --worker-runtime --apply
rm /tmp/state/bad-bus
printf -v image 'sha256:%064d' 9
expect mutable-image 2 "${diag[@]}" --smoke wti-bot latest
expect smoke 0 "${diag[@]}" --smoke wti-bot "$image"
[[ ! -e /tmp/state/cid ]]
touch /tmp/state/bad-stop
expect stop-failure 1 "${diag[@]}" --smoke wti-bot "$image"
[[ ! -e /tmp/state/cid ]]
rm /tmp/state/bad-stop
touch /tmp/state/bad-mount
: >/tmp/state/podman
expect unexpected-mount 1 "${diag[@]}" --smoke wti-bot "$image"
[[ ! -e /tmp/state/cid && ! -e /tmp/state/forbidden ]]
! grep -Fxq 'local start' /tmp/state/podman
