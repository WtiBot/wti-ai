#!/usr/bin/env bash
# A local Linux release smoke. Supply the already verified public release asset.
set -euo pipefail
[[ $# == 1 && $EUID != 0 ]] || { echo 'Usage (non-root): test-runner-runtime.sh RUNNER_ARCHIVE' >&2; exit 2; }
archive=$(realpath -e -- "$1")
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$here/tower-offline-boot.sh"
source "$here/offline-proof-guest.sh"
: "${runner_version:?host release version}" "${runner_digest:?host release digest}"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# Test manifest validation without extracting any of the negative entries.
line='-rwxr-xr-x 1/1 8 2026-10-26 08:25 ./bin/Runner.Listener'
check_runner_members <<< "$line"
for row in "${line/Runner.Listener/..\/unexpected}" "${line/-rwxr-xr-x/lrwxrwxrwx}" "${line/-rwxr-xr-x/-rwsr-xr-x}" "${line/\.\/bin\//\/bin\/}"; do
    if check_runner_members <<< "$row"; then echo "Unexpected accepted member: $row" >&2; exit 1; fi
done
if printf '%s\n%s\n' "$line" "$line" | check_runner_members; then exit 1; fi
if (ldd() { echo 'libfixture.so.1 => not found'; }; check_runner_elf /bin/true) > "$work/missing.log" 2>&1; then exit 1; fi
grep -F 'libfixture.so.1 => not found' "$work/missing.log" >/dev/null
grep -F 'Unresolved shared library for /bin/true' "$work/missing.log" >/dev/null
echo 'PASS missing dependency reports its exact soname and consuming ELF'
echo 'PASS extraction rejects unsafe paths, links, privileged modes and duplicate members'
launch() {
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$work" LC_ALL=C \
        unshare --user --map-current-user --net setpriv --no-new-privs \
        bash -ec 'source "$1"; runner_runtime "$2" "$3" "$4"' _ "$here/offline-proof-guest.sh" "$archive" "$1" "$2"
}
if launch "$runner_version" "$(printf '%064d' 0)" > "$work/rejected.log" 2>&1; then exit 1; fi
grep -F 'FAILED' "$work/rejected.log" >/dev/null
compgen -G "$work/runner-proof.*" >/dev/null && exit 1
echo 'PASS wrong digest stopped before extraction'
launch "$runner_version" "$runner_digest"
