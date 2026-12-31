#!/bin/bash
# SPDX-License-Identifier: EPL-2.0
# Synthetic host only. Receipt JSONs are test-owned authoritative inputs.
set -euo pipefail
d=$(dirname -- "$0")
module_dir=$(cat "$d/module-dir")
exec 9>"$d/lock"
flock -x 9
reconcile() {
    jq -cen -L "$module_dir" --slurpfile s "$d/state" --slurpfile o "$d/observed" '
        include "outcome-v2"; {state:$s[0],observed:$o[0]} | reconcile_outcome'
}
case "$1" in
    snapshot)
        jq -e '.result=="matched"' <<<"$(reconcile)" >/dev/null
        cat "$d/snapshot"
        ;;
    admit)
        jq -e '.result=="matched"' <<<"$(reconcile)" >/dev/null
        snap=$(cat)
        digest=$(printf '%s' "$snap" | sha256sum)
        [[ "${digest%% *}" == "$6" && "$snap" == "$(jq -c . "$d/snapshot")" ]]
        jq -e -n --argjson snap "$snap" --slurpfile cur "$d/state" --arg w "$2" --arg r "$3" --arg t "$4" --arg rev "$5" '
            $snap.workerId==$w and $snap.runId==$r and $snap.turnId==$t and $snap.revision==$rev and
            ($snap.assignments | length==1 and .[0].questId==$cur[0].questId and .[0].outcome==$cur[0].contract)' >/dev/null
        jq -c --arg hash "$6" '
            {workerId,runId,turnId,revision,snapshotSha256:$hash,
             questId:.assignments[0].questId} + (.assignments[0].outcome|del(.acceptanceIds))' <<<"$snap" > "$d/admitted"
        jq -c 'del(.questId,.generation,.outcomeRev,.expectedRef,.expectedHead) + {admitted:true}' "$d/admitted"
        ;;
    clock-out)
        jq -e --arg w "$2" --arg r "$3" --arg t "$4" --arg rev "$5" '
            .workerId==$w and .runId==$r and .turnId==$t and .revision==$rev' "$d/admitted" >/dev/null
        printf '%s\n' "$6" > "$d/closed"
        ;;
    reconcile)
        reconcile
        ;;
    record-outcome)
        # The caller names a receipt, not its proof kind, grade, head, or generation.
        [[ $# == 2 && "$2" =~ ^[a-z][a-z0-9-]*$ ]]
        evidence="$d/receipt-$2"
        test -f "$evidence"
        jq -e --arg id "$2" '.proof.receiptId==$id' "$evidence" >/dev/null
        r=$(jq -cen -L "$module_dir" --slurpfile s "$d/state" --slurpfile o "$d/observed" \
            --slurpfile a "$d/admitted" --slurpfile e "$evidence" '
            include "outcome-v2";
            {state:$s[0],observed:$o[0],admission:$a[0],evidence:$e[0]} | record_outcome')
        if jq -e '.result=="recorded"' <<<"$r" >/dev/null; then
            temp=$(mktemp "$d/.state.XXXXXX")
            jq -c '.state' <<<"$r" > "$temp"
            mv -- "$temp" "$d/state"
        fi
        printf '%s\n' "$r"
        ;;
    *) exit 2 ;;
esac
