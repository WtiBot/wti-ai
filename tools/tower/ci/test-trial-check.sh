#!/usr/bin/env bash
# Offline through the public CLI. All API replies, domains and disks are fixtures.
set -euo pipefail
check=$(cd -- "$(dirname -- "$0")" && pwd)/trial-check.sh
umask 077
st=$(mktemp -d); trap 'rm -rf -- "$st"' EXIT
export ST="$st" PATH="$st:$PATH"
export REPO=example/trial SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa OLD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
export BLOB=cccccccccccccccccccccccccccccccccccccccc
export UUID=11111111-2222-3333-4444-555555555555
export DISK="$st/trial/overlay.qcow2"
mkdir -p "$st/trial"; touch "$DISK"
cat > "$st/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 6 && $1 == api && $2 == --hostname && $3 == github.com && $4 == --method && $5 == GET ]]
p=${6#"repos/$REPO"}
state=queued; verdict=null
if [[ -e $ST/done ]]; then state=completed; verdict='"success"'; fi
case "$p" in
 '') printf '{"full_name":"%s","private":true,"fork":false,"archived":false}' "$REPO" ;;
 '/actions/runners?per_page=1') if [[ -e $ST/orphan ]]; then echo '{"total_count":1,"runners":[{}]}'; else echo '{"total_count":0,"runners":[]}'; fi ;;
 /branches/main) echo "{\"commit\":{\"sha\":\"$SHA\"}}" ;;
 /contents/*) val=$BLOB; if [[ -e $ST/different && $p == *"$OLD" ]]; then val=$OLD; fi; echo "{\"type\":\"file\",\"sha\":\"$val\"}" ;;
 /actions/runs/12|/actions/runs/11)
    id=${p##*/}; sha=$SHA; file=tower-one-job; actor=owner
    if [[ $id == 11 ]]; then sha=$OLD; file=tower-ci-smoke; state=completed; verdict='"success"'; fi
    [[ ! -e $ST/actor ]] || actor=other
    jq -n --argjson id "$id" --arg repo "$REPO" --arg sha "$sha" --arg actor "$actor" --arg file "$file" --arg state "$state" --argjson verdict "$verdict" \
      '{id:$id,repository:{full_name:$repo},head_repository:{full_name:$repo},head_branch:"main",head_sha:$sha,actor:{login:$actor},triggering_actor:{login:$actor},event:"workflow_dispatch",run_attempt:1,path:(".github/workflows/"+$file+".yml"),status:$state,conclusion:$verdict}' ;;
 /actions/runs/11/attempts/1/jobs*) echo '{"total_count":1,"jobs":[{"conclusion":"success","labels":["ubuntu-24.04"]}]}' ;;
 /actions/runs/12/attempts/1/jobs*)
    id=0; name=""; if [[ -e $ST/done ]]; then id=20; name=tower-wti-ci-12; fi
    jq -n --arg sha "$SHA" --arg status "$state" --arg name "$name" --argjson id "$id" --argjson verdict "$verdict" \
       '{total_count:1,jobs:[{name:"tower-offline",labels:["tower-wti-ci-12"],head_sha:$sha,status:$status,conclusion:$verdict,runner_id:$id,runner_name:$name}]}' ;;
 '/actions/runs?status=queued&per_page=2') echo '{"total_count":1,"workflow_runs":[{"id":12}]}' ;;
 '/actions/runs?status=in_progress&per_page=2') if [[ -e $ST/other ]]; then echo '{"total_count":1,"workflow_runs":[{}]}'; else echo '{"total_count":0,"workflow_runs":[]}'; fi ;;
 /actions/runs\?status=*) echo '{"total_count":0,"workflow_runs":[]}' ;;
 *) exit 88 ;;
esac
MOCK
cat > "$st/virsh" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $1 == --readonly && $2 == -c && $3 == qemu:///session ]]
case "$4" in
    dumpxml)
        extra=''; [[ ! -e $ST/share ]] || extra='<filesystem/>'
        printf '<domain type="qemu"><uuid>%s</uuid><devices><disk type="file" device="disk"><driver type="qcow2"/><source file="%s"/></disk><interface type="network"><source network="trial"/></interface>%s</devices></domain>\n' "$UUID" "$DISK" "$extra" ;;
    domstate) echo running ;;
    list) [[ ! -e $ST/virsh-error ]] || exit 88; if [[ -e $ST/listed ]]; then echo "$UUID"; fi ;;
    *) exit 88 ;;
esac
MOCK
chmod +x "$st/gh" "$st/virsh"
unset GH_TOKEN GITHUB_TOKEN
ok() { local label=$1; shift; "$@" >/dev/null; echo "PASS $label"; }
reject() { local label=$1; shift; if "$@" >/dev/null 2>&1; then echo "Unexpected success: $label" >&2; exit 1; fi; echo "PASS rejected $label"; }
queue=("$check" queue "$REPO" main "$SHA" owner 12 11)
ok sole-queued "${queue[@]}"
touch "$st/different"; reject changed-source "${queue[@]}"; rm "$st/different"
touch "$st/other"; reject competing-run "${queue[@]}"; rm "$st/other"
touch "$st/actor"; reject wrong-actor "${queue[@]}"; rm "$st/actor"
touch "$st/done"; result=("$check" outcome "$REPO" main "$SHA" owner 12)
ok assigned "${result[@]}" 20; reject wrong-runner "${result[@]}" 21
touch "$st/orphan"; reject orphan "$check" retired "$REPO"; rm "$st/orphan"
ok retired "$check" retired "$REPO"
before=("$check" vm-before qemu:///session "$UUID" "$st/trial" "$DISK" trial)
"${before[@]}" > "$st/receipt"; jq -e --arg u "$UUID" '.uuid==$u' "$st/receipt" >/dev/null; echo 'PASS vm-before'
touch "$st/share"; reject host-share "${before[@]}"; rm "$st/share"
after=("$check" vm-after "$st/receipt")
reject storage-still-present "${after[@]}"
rm "$DISK"; rmdir "$st/trial"
touch "$st/listed"; reject domain-still-present "${after[@]}"; rm "$st/listed"
touch "$st/virsh-error"; reject hypervisor-unavailable "${after[@]}"; rm "$st/virsh-error"
ok vm-absent "${after[@]}"
