#!/usr/bin/env bash
# SPDX-License-Identifier: EPL-2.0
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

usage() {
    printf '%s\n' 'worker-runtime.sh --check USER' 'worker-runtime.sh --verify-local USER' \
        'worker-runtime.sh --smoke USER sha256:LOCAL_IMAGE_ID'
}
fail() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }

# Run from a traversable directory; never inherit the caller's Podman connection,
# SSH agent, proxy, credentials or home. setpriv also avoids opening a PAM session.
worker_cmd() (
    cd /
    local switch=()
    if (( EUID == 0 )); then switch=(setpriv --reuid="$uid" --regid="$gid" --init-groups); fi
    "${switch[@]}" env -i PATH="$PATH" LC_ALL=C HOME="$home" USER="$worker" LOGNAME="$worker" \
        XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"
)
local_podman() { worker_cmd podman --remote=false "$@"; }

smoke() (
    umask 077
    local image=${1#sha256:} resolved tag name cid policy status
    resolved=$(local_podman image inspect --format '{{.ID}}' "$image") || fail 'Image is not preloaded.'
    [[ ${resolved#sha256:} == "${image#sha256:}" ]] || fail 'Local image ID mismatch.'
    tag=$(cat /proc/sys/kernel/random/uuid)
    [[ $tag =~ ^[[:xdigit:]-]{36}$ ]] || fail 'Cannot allocate a unique test name.'
    name=worker-smoke-$tag
    cleanup() {
        local rc=$1 found owner
        trap - EXIT
        set +e
        local_podman container exists "$name"; found=$?
        case $found in
            0)
                owner=$(local_podman container inspect --format '{{.ID}} {{index .Config.Labels "smoke-id"}}' "$name")
                if [[ $owner =~ ^([[:xdigit:]]{64})[[:space:]](.+)$ && ${BASH_REMATCH[2]} == "$tag" ]]; then
                    local_podman rm --force "${BASH_REMATCH[1]}" >/dev/null || rc=1
                else
                    printf 'Cleanup refused: ownership of %s could not be verified.\n' "$name" >&2; rc=1
                fi ;;
            1) ;; # Already absent.
            *) rc=1 ;;
        esac
        local_podman container exists "$name"
        if [[ $? != 1 ]]; then printf 'Cleanup unverified for %s\n' "$name" >&2; rc=1
        else printf 'Cleanup verified for %s\n' "$name"; fi
        exit "$rc"
    }
    trap 'cleanup "$?"' EXIT
    trap 'exit 1' HUP INT TERM
    cid=$(local_podman create --pull=never --name "$name" --label "smoke-id=$tag" \
        --network=none --no-hosts --http-proxy=false --unsetenv-all --image-volume=ignore \
        --read-only --read-only-tmpfs=false --cap-drop=all --security-opt=no-new-privileges \
        --pids-limit=32 --memory=64m --user=65534:65534 --workdir=/ --entrypoint=/bin/sh \
        "$image" -c 'trap "exit 0" TERM; echo worker-smoke-ready; while :; do sleep 1; done')
    [[ $cid =~ ^[[:xdigit:]]{64}$ ]] || fail 'No full container ID returned.'
    policy=$(local_podman container inspect --format '{{len .Mounts}} {{.HostConfig.NetworkMode}} {{.HostConfig.Privileged}}' "$cid")
    [[ $policy == '0 none false' ]] || fail 'Unexpected mounts, network or privilege; refusing to start.'
    local_podman start "$cid" >/dev/null
    status=$(local_podman container inspect --format '{{.State.Status}}' "$cid")
    [[ $status == running ]] || fail "Expected running; received $status."
    local attempt ready=
    for attempt in {1..20}; do
        ready=$(local_podman logs --tail 1 "$cid") || fail 'Cannot read smoke readiness.'
        [[ $ready == worker-smoke-ready ]] && break
        sleep 0.25
    done
    [[ $ready == worker-smoke-ready ]] || fail 'Smoke process did not signal readiness.'
    local_podman stop --time 10 "$cid" >/dev/null
    status=$(local_podman container inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$cid")
    [[ $status == 'exited 0' || $status == 'stopped 0' ]] || fail "Expected clean exit; received $status."
    printf 'Start/stop verified for %s\n' "$cid"
)

main() {
    local mode=${1:-} worker=${2:-} uid gid home runtime record info owner version linger
    case $mode in
        --help|-h) usage; return ;;
        --check|--verify-local) [[ $# == 2 ]] || { usage >&2; exit 2; } ;;
        --smoke) [[ $# == 3 && $3 =~ ^sha256:[a-f0-9]{64}$ ]] || { usage >&2; exit 2; } ;;
        *) usage >&2; exit 2 ;;
    esac
    [[ $worker =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || fail 'Expected an explicit local worker login.'
    record=$(getent -s files passwd "$worker") || fail 'Local worker account missing.'
    IFS=: read -r _ _ uid gid _ home _ <<< "$record"
    [[ $uid =~ ^[1-9][0-9]*$ && $gid =~ ^[1-9][0-9]*$ ]] && (( uid >= 1000 && uid < 60000 && gid >= 1000 && gid < 60000 )) ||
        fail 'Expected a normal non-root worker.'
    [[ $(id -u "$worker") == "$uid" && $(id -g "$worker") == "$gid" ]] || fail 'Local identity mismatch.'
    (( EUID == 0 || EUID == uid )) || fail 'Run as the selected worker or its administrator.'
    [[ $home == /* && $home != / && -d $home && ! -L $home && $(stat -c %u "$home") == "$uid" ]] || fail 'Unexpected worker home.'
    [[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] || fail 'Expected cgroup v2.'
    runtime=/run/user/$uid
    linger=$(loginctl show-user "$worker" --property=Linger --value) || fail 'Cannot inspect linger.'
    [[ $linger == yes ]] || fail 'Linger is disabled.'
    systemctl is-active --quiet "user@$uid.service" || fail 'User manager is inactive.'
    [[ -d $runtime && ! -L $runtime && $(stat -c '%u:%a' "$runtime") == "$uid:700" ]] ||
        fail 'Missing or unsafe worker runtime directory.'
    version=$(worker_cmd systemctl --user show --property=Version --value) || fail 'User manager probe failed.'
    [[ -n $version ]] || fail 'User manager returned no version.'
    owner=$(worker_cmd busctl --user --timeout=5s call org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus NameHasOwner s org.freedesktop.systemd1) || fail 'Worker session bus probe failed.'
    [[ $owner == 'b true' ]] || fail 'User systemd is absent from the worker bus.'
    printf 'Verified %s: linger, user systemd, D-Bus, cgroup v2.\n' "$worker"
    local fmt='{{.Host.Security.Rootless}} {{.Host.CgroupsVersion}} {{.Host.CgroupManager}}'
    if [[ $mode == --check ]]; then
        # Local podman info may initialize its store. Query only an already-active
        # user API for a read-only audit; never enable the API to satisfy a check.
        if ! worker_cmd systemctl --user is-active --quiet podman.service; then
            printf '%s\n' 'Incomplete: Podman API inactive or unavailable. --verify-local performs a local probe.' >&2
            return 3
        fi
        info=$(worker_cmd podman --remote --url "unix://$runtime/podman/podman.sock" info --format "$fmt") ||
            fail 'Existing Podman API probe failed.'
    else
        info=$(local_podman info --format "$fmt") || fail 'Local Podman probe failed.'
    fi
    [[ $info == 'true v2 systemd' ]] || fail "Expected rootless Podman on v2/systemd; received '$info'."
    printf 'Verified %s: rootless Podman, systemd cgroup manager.\n' "$worker"
    if [[ $mode == --smoke ]]; then smoke "$3"; fi
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
