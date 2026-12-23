#!/usr/bin/env bash
set -euo pipefail
fail() { printf '%s\n' "$*" >&2; exit 1; }
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
case ${1:-} in
    --fixture)
        [[ $# == 1 ]] || exit 2
        # Workstation-only compiler proof. Never substituted in the Actions job.
        exec env -i PATH="$PATH" bash "$here/build-fixture.sh" --allow-jdk-only ;;
    --image) [[ $# == 2 || ( $# == 3 && $3 == --pull ) ]] || exit 2 ;;
    *) echo 'Usage: verify.sh --fixture | --image registry/path@sha256:DIGEST [--pull]' >&2; exit 2 ;;
esac
image=$2
[[ $image =~ ^[a-z0-9]+([.-][a-z0-9]+)+(:[0-9]+)?/[a-z0-9][a-z0-9._/-]*@sha256:[a-f0-9]{64}$ ]] ||
    fail 'A fully qualified immutable registry image is required.'
(( EUID != 0 )) || fail 'Use a non-root worker.'
engine() { podman --remote=false "$@"; }
[[ $(engine info --format '{{.Host.Security.Rootless}}') == true ]] || fail 'Local rootless Podman required.'
umask 077
scratch=$(mktemp -d)
cleanup() {
    local rc=$? cid found=0
    trap - EXIT
    trap '' HUP INT TERM
    if [[ -s $scratch/cid ]]; then
        cid=$(<"$scratch/cid")
        if [[ $cid =~ ^[a-f0-9]{64}$ ]]; then
            engine rm -f "$cid" >/dev/null || rc=1
            engine container exists "$cid" || found=$?
            if (( found == 1 )); then echo "Removed container $cid"
            else echo "Cleanup unverified for $cid" >&2; rc=1; fi
        else echo 'Invalid container ID; verify cleanup on the disposable worker.' >&2; rc=1; fi
    fi
    rm -rf -- "$scratch"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
if [[ ${3:-} == --pull ]]; then
    printf '%s\n' '{"auths":{}}' > "$scratch/auth.json"
    engine pull --authfile "$scratch/auth.json" --tls-verify=true "$image" >/dev/null
fi
# Resolve the exact digest locally. Use only the resulting content ID for creation.
id=$(engine image inspect --format '{{.ID}}' "$image") || fail 'Preload the approved digest.'
id=${id#sha256:}
[[ $id =~ ^[a-f0-9]{64}$ ]] || fail 'Invalid local image ID.'
engine create --cidfile "$scratch/cid" -i --pull=never --network=none --no-hosts \
    --http-proxy=false --image-volume=ignore --cap-drop=all --security-opt=no-new-privileges \
    --read-only --read-only-tmpfs=false --tmpfs /tmp:rw,nosuid,nodev,mode=1777,size=768m \
    --user 65534:65534 --workdir /tmp --pids-limit 512 --memory 2g --cpus 2 \
    --entrypoint /bin/bash "$id" -s >/dev/null
cid=$(<"$scratch/cid")
[[ $cid =~ ^[a-f0-9]{64}$ ]] || fail 'Missing full container ID.'
engine container inspect "$cid" | jq -e '
    length == 1 and (.[0] | .HostConfig.NetworkMode == "none" and
    .HostConfig.Privileged == false and .HostConfig.ReadonlyRootfs == true and
    all(.Mounts[]?; .Type == "tmpfs" and .Destination == "/tmp"))' >/dev/null ||
    fail 'Unexpected container policy; refused to start.'
# Only the reviewed fixture bytes enter the container through stdin.
engine start --attach --interactive "$cid" < "$here/build-fixture.sh"
[[ $(engine inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$cid") =~ ^(exited|stopped)\ 0$ ]] ||
    fail 'Offline build did not exit cleanly.'
printf 'PASS image=%s local-id=%s network=none\n' "$image" "$id"
