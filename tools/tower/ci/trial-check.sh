#!/usr/bin/env bash
# Read-only checks. GitHub modes run in the owner's session; VM modes run on its controller.
set -euo pipefail
export LC_ALL=C
usage() {
    cat <<'HELP'
trial-check.sh queue REPO BRANCH SHA ACTOR RUN_ID HOSTED_RUN_ID
trial-check.sh outcome REPO BRANCH SHA ACTOR RUN_ID RUNNER_ID
trial-check.sh retired REPO
trial-check.sh vm-before LIBVIRT_URI UUID TRIAL_DIRECTORY OVERLAY_FILE LIBVIRT_NETWORK
trial-check.sh vm-after RECEIPT_JSON
HELP
}
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
ghget() { gh api --hostname github.com --method GET "$1"; }
repo_check() {
    [[ $repo =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || fail 'Expected owner/repo.'
    ghget "repos/$repo" | jq -e --arg repo "$repo" '
        .full_name == $repo and .private == true and .fork == false and .archived == false' >/dev/null ||
        fail 'Expected the exact approved private independent repository.'
}
empty_inventory() {
    ghget "repos/$repo/actions/runners?per_page=1" |
        jq -e '.total_count == 0 and .runners == []' >/dev/null || fail 'Repository runner inventory is nonempty or unavailable.'
}
run_check() {
    [[ $sha =~ ^[0-9a-f]{40}$ && $run =~ ^[1-9][0-9]*$ && $other =~ ^[1-9][0-9]*$ ]] || fail 'Expected a full lowercase SHA and positive IDs.'
    git check-ref-format "refs/heads/$branch" >/dev/null || fail 'Invalid branch.'
    local path=.github/workflows/tower-one-job.yml
    runjson=$(ghget "repos/$repo/actions/runs/$run")
    jq -e --arg repo "$repo" --arg branch "$branch" --arg sha "$sha" --arg actor "$actor" --arg path "$path" --arg id "$run" '
        (.id|tostring)==$id and .repository.full_name==$repo and .head_repository.full_name==$repo and
        .head_branch==$branch and .head_sha==$sha and .actor.login==$actor and .triggering_actor.login==$actor and
        .event=="workflow_dispatch" and .run_attempt==1 and .path==$path' <<<"$runjson" >/dev/null || fail 'Run identity mismatch.'
    jobs=$(ghget "repos/$repo/actions/runs/$run/attempts/1/jobs?per_page=2")
    jq -e --arg label "tower-wti-ci-$run" --arg sha "$sha" '
        .total_count==1 and (.jobs|length)==1 and (.jobs[0] | .name=="tower-offline" and .head_sha==$sha and .labels==[$label])' \
        <<<"$jobs" >/dev/null || fail 'Expected exactly one dedicated Tower job.'
}
owner_check() {
    local mode=$1 repo=$2 branch=$3 sha=$4 actor=$5 run=$6 other=$7 jobs runjson
    repo_check
    run_check
    if [[ $mode == outcome ]]; then
        jq -e '.status=="completed" and .conclusion=="success"' <<<"$runjson" >/dev/null || fail 'Run did not succeed.'
        jq -e --arg name "tower-wti-ci-$run" --arg id "$other" '
            .jobs[0] | .status=="completed" and .conclusion=="success" and .runner_name==$name and (.runner_id|tostring)==$id' \
            <<<"$jobs" >/dev/null || fail 'Job did not succeed on the recorded runner.'
        printf 'PASS assignment run=%s runner=%s sha=%s\n' "$run" "$other" "$sha"
        return
    fi
    [[ $run != "$other" ]] || fail 'Expected distinct hosted and Tower runs.'
    empty_inventory
    jq -e '(.status=="queued" or .status=="in_progress") and .conclusion==null' <<<"$runjson" >/dev/null || fail 'Run is not queued.'
    jq -e '.jobs[0] | .status=="queued" and ((.runner_id // 0)==0)' <<<"$jobs" >/dev/null || fail 'Job is not awaiting assignment.'
    local ref hosted previous hosted_jobs base_sha current prior file state
    ref=$(jq -rn --arg ref "$branch" '$ref|@uri')
    current=$(ghget "repos/$repo/branches/$ref" | jq -er '.commit.sha')
    [[ $current == "$sha" ]] || fail 'Branch moved.'
    hosted=$(ghget "repos/$repo/actions/runs/$other")
    base_sha=$(jq -er --arg repo "$repo" --arg branch "$branch" --arg id "$other" '
        select((.id|tostring)==$id and .repository.full_name==$repo and .head_repository.full_name==$repo and
        .event=="workflow_dispatch" and .run_attempt==1 and .head_branch==$branch and
        .path==".github/workflows/tower-ci-smoke.yml" and .status=="completed" and .conclusion=="success") | .head_sha' <<<"$hosted")
    [[ $base_sha =~ ^[0-9a-f]{40}$ ]] || fail 'Hosted proof SHA unavailable.'
    hosted_jobs=$(ghget "repos/$repo/actions/runs/$other/attempts/1/jobs?per_page=2")
    jq -e '.total_count==1 and (.jobs|length)==1 and (.jobs[0]|.conclusion=="success" and (.labels|index("ubuntu-24.04")!=null))' \
        <<<"$hosted_jobs" >/dev/null || fail 'Expected successful hosted proof. Confirm its runner externally.'
    for file in verify.sh build-fixture.sh; do
        current=$(ghget "repos/$repo/contents/tools/tower/ci/$file?ref=$sha" | jq -er 'select(.type=="file")|.sha')
        prior=$(ghget "repos/$repo/contents/tools/tower/ci/$file?ref=$base_sha" | jq -er 'select(.type=="file")|.sha')
        [[ $current =~ ^[0-9a-f]{40}$ && $current == "$prior" ]] || fail "Hosted proof input differs: $file"
    done
    for state in queued in_progress waiting pending requested; do
        previous=$(ghget "repos/$repo/actions/runs?status=$state&per_page=2")
        jq -e --arg state "$state" --arg run_state "$(jq -er '.status' <<<"$runjson")" --arg id "$run" 'if $state==$run_state then
            .total_count==1 and (.workflow_runs|length)==1 and (.workflow_runs[0].id|tostring)==$id
            else .total_count==0 and .workflow_runs==[] end' <<<"$previous" >/dev/null || fail "Competing or unverifiable $state run."
    done
    printf 'PASS queue=%s label=tower-wti-ci-%s sha=%s hosted=%s\n' "$run" "$run" "$sha" "$other"
}
uri_check() { [[ $1 == qemu:///system || $1 == qemu:///session ]] || fail 'Expected a local libvirt URI.'; }
uuid_check() { [[ $1 =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || fail 'Invalid VM UUID.'; }
controller_id() {
    local machine
    read -r machine < /etc/machine-id || return 1
    [[ $machine =~ ^[a-f0-9]{32}$ ]] || return 1
    printf '%s' "$machine" | sha256sum | cut -d' ' -f1
}
vm_before() {
    local uri=$1 uuid=$2 dir=$3 disk=$4 network=$5 xml parent controller parent_id
    uri_check "$uri"; uuid_check "$uuid"
    [[ $dir == /* && $dir != / && $(realpath -e -- "$dir") == "$dir" && -d $dir ]] || fail 'Expected a canonical private trial directory.'
    [[ -f $disk && $(realpath -e -- "$disk") == "$disk" && ${disk%/*} == "$dir" ]] || fail 'Expected the trial overlay directly inside its directory.'
    parent=$(dirname -- "$dir")
    xml=$(virsh --readonly -c "$uri" dumpxml "$uuid")
    xp() { xmllint --nonet --xpath "$1" - <<<"$xml"; }
    [[ $(xp 'string(/domain/uuid)') == "$uuid" && $(virsh --readonly -c "$uri" domstate "$uuid") == running ]] || fail 'Expected the running disposable VM.'
    [[ $(xp 'string(/domain/@type)') =~ ^(kvm|qemu)$ ]] || fail 'Expected a QEMU system VM.'
    [[ $(xp 'count(/domain/devices/disk)') == 1 && $(xp 'string(/domain/devices/disk/@type)') == file &&
       $(xp 'string(/domain/devices/disk/@device)') == disk && $(xp 'string(/domain/devices/disk/driver/@type)') == qcow2 &&
       $(xp 'string(/domain/devices/disk/source/@file)') == "$disk" ]] || fail 'Unexpected guest disk.'
    [[ $(xp 'count(/domain/devices/interface)') == 1 && $(xp 'string(/domain/devices/interface/@type)') == network &&
       $(xp 'string(/domain/devices/interface/source/@network)') == "$network" && -n $network ]] || fail 'Unexpected guest network.'
    [[ $(xp 'count(/domain/devices/filesystem|/domain/devices/hostdev|/domain/devices/vsock|/domain/devices/graphics|/domain/devices/channel|/domain/devices/redirdev|/domain/devices/parallel|/domain/devices/serial[not(@type="pty")]|/domain/devices/console[not(@type="pty")]|/domain/devices/interface/portForward|/domain/*[local-name()="commandline"])') == 0 ]] || fail 'Unexpected guest device or QEMU override.'
    controller=$(controller_id) || fail 'Cannot identify controller.'
    parent_id=$(stat -Lc '%d:%i' -- "$parent") || fail 'Cannot identify storage parent.'
    jq -n --arg uri "$uri" --arg uuid "$uuid" --arg dir "$dir" --arg disk "$disk" --arg parent "$parent" \
        --arg parent_id "$parent_id" --arg controller "$controller" \
        '{uri:$uri,uuid:$uuid,dir:$dir,disk:$disk,parent:$parent,parent_id:$parent_id,controller:$controller}'
}
vm_after() {
    local record uri uuid dir parent parent_id controller domains
    record=$(cat -- "$1")
    uri=$(jq -er '.uri' <<<"$record"); uuid=$(jq -er '.uuid' <<<"$record"); dir=$(jq -er '.dir' <<<"$record")
    parent=$(jq -er '.parent' <<<"$record"); parent_id=$(jq -er '.parent_id' <<<"$record"); controller=$(jq -er '.controller' <<<"$record")
    uri_check "$uri"; uuid_check "$uuid"
    [[ $dir == /* && $dir != / && $(dirname -- "$dir") == "$parent" && -d $parent &&
       -x $parent && -r $parent && $(realpath -e -- "$parent") == "$parent" &&
       $(stat -Lc '%d:%i' -- "$parent") == "$parent_id" && $controller =~ ^[a-f0-9]{64}$ && $(controller_id) == "$controller" ]] || fail 'Controller or storage parent mismatch.'
    domains=$(virsh --readonly -c "$uri" list --all --uuid) || fail 'Could not enumerate VM inventory.'
    [[ $'\n'$domains$'\n' != *$'\n'"$uuid"$'\n'* && ! -e $dir && ! -L $dir ]] || fail 'VM definition or trial directory still exists.'
    printf 'PASS VM and trial storage absent uuid=%s\n' "$uuid"
}
case ${1:-} in
    queue|outcome) [[ $# == 7 ]] || { usage >&2; exit 2; }; owner_check "$@" ;;
    retired) [[ $# == 2 ]] || exit 2; repo=$2; repo_check; empty_inventory; echo 'PASS repository runner inventory empty' ;;
    vm-before) [[ $# == 6 ]] || exit 2; shift; vm_before "$@" ;;
    vm-after) [[ $# == 2 ]] || exit 2; vm_after "$2" ;;
    -h|--help) usage ;;
    *) usage >&2; exit 2 ;;
esac
