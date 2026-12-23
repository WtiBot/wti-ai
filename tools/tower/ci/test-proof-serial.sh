#!/usr/bin/env bash
# Unprivileged Linux PTYs. Closing a master makes writes on its open slave fail.
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
if [[ ${1:-} == --with-tty ]]; then
    source "$here/offline-proof-guest.sh"
    live=$(tty)
    serial=$case_dir/ttyS0
    log=$case_dir/guest.log
    script -qec 'tty > "$case_dir/old"; while [ ! -e "$case_dir/release" ]; do sleep 0.05; done'         /dev/null </dev/null > "$case_dir/old-output" &
    master=$!
    until [[ -s $case_dir/old ]]; do sleep 0.05; done
    ln -s -- "$(< "$case_dir/old")" "$serial"
    exec {old_fd}>"$serial"
    exec > >(tee --output-error=warn -a "$log" "$serial" >/dev/null 2>>"$log") 2>&1
    export phase mirror_pid
    mirror_pid=$!
    echo BEFORE
    until grep -q BEFORE "$case_dir/old-output"; do sleep 0.05; done
    touch "$case_dir/release"
    wait "$master"
    if printf 'stale\n' 1>&"$old_fd" 2>"$case_dir/write-error"; then exit 80; fi
    grep -Fiq 'Input/output error' "$case_dir/write-error"
    exec {old_fd}>&-
    echo AFTER
    # A hardware tty can be reopened after vhangup. The fixture switches the
    # stable device name to a second live PTY after the first master closes.
    rm "$serial"
    if [[ $mode != undelivered ]]; then ln -s "$live" "$serial"; fi
    if [[ $mode == runner ]]; then
        export proof_marker=TOWER_RUNNER_V1
        export receipt_pins=" $runner_version $runner_digest"
    fi
    phase=complete
    trap 'rc=$?; trap - EXIT; finish_proof "$rc" "$serial" "$log"; exit $?' EXIT
    if [[ $mode == fail ]]; then phase=packages; exit 37; fi
    exit 0
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export proof_test="$here/test-proof-serial.sh" uuid=11111111-1111-4111-8111-111111111111
sha=$(printf '%064d' 7)
export sha
source "$here/tower-offline-boot.sh"
export runner_version runner_digest
for mode in pass fail undelivered runner; do
    export mode case_dir="$work/$mode"
    mkdir "$case_dir"
    rc=0
    SHELL=/bin/bash timeout -k 1 12 script -qec 'exec bash "$proof_test" --with-tty' /dev/null         < /dev/null > "$case_dir/proof.serial" || rc=$?
    grep -Fxq AFTER "$case_dir/guest.log"
    seen=$(if [[ $mode == runner ]]; then runner_lane; fi; export dir=$case_dir expected_sha=$sha; proof_serial)
    case $mode in
        pass|runner) [[ $rc == 0 && $seen == 'pass complete 0' ]] ;;
        fail) [[ $rc == 37 && $seen == 'fail packages 37' ]] ;;
        undelivered) [[ $rc == 1 && -z $seen && ! -e $case_dir/ttyS0 ]]
            grep -Fxq 'Final serial delivery failed.' "$case_dir/guest.log" ;;
    esac
    marker="TOWER_PROOF_V1 $uuid $sha ${seen:-pass complete 0}"
    if [[ $mode == runner ]]; then marker="TOWER_RUNNER_V1 $uuid $sha $seen $runner_version $runner_digest"; fi
    grep -Fxq "$marker" "$case_dir/guest.log"
    echo "PASS stale tty EIO, guest log retained, delivery=$mode exit=$rc"
done
