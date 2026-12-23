#!/usr/bin/env bash
# Offline entry-point tests. Only the fake programs below receive SSH arguments.
set -euo pipefail
helper=$(cd -- "$(dirname -- "$0")" && pwd)/check-ssh.sh
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/bin" "$fixture/inputs"
export PATH="$fixture/bin:$PATH" fixture
: > "$fixture/inputs/identity with spaces"
# Synthetic test values only; no key material or site pin is needed.
printf -v pin 'SHA256:%043d' 0
export pin
host=example.invalid port=2201 login=testuser
export host port login
cat > "$fixture/bin/ssh-keyscan" <<'FAKE'
#!/usr/bin/env bash
set -eu
[[ $# == 7 && $1 == -T && $2 == 5 && $3 == -p && $4 == "$port" &&
   $5 == -t && $6 == ed25519 && $7 == "$host" ]]
row="[$host]:$port ssh-ed25519 synthetic"
if [[ $port == 22 ]]; then row="$host ssh-ed25519 synthetic"; fi
case "$scenario" in
    empty) exit 0 ;;
    scanerror) exit 1 ;;
    extra) printf '%s\n' "$row" "$row" ;;
    wronghost) printf '%s\n' 'other.invalid ssh-ed25519 synthetic' ;;
    badtype) printf '%s\n' "[$host]:$port ssh-rsa synthetic" ;;
    *) printf '%s\n' "$row" ;;
esac
FAKE
cat > "$fixture/bin/ssh-keygen" <<'FAKE'
#!/usr/bin/env bash
set -eu
[[ $# == 4 && $1 == -E && $2 == sha256 && $3 == -lf && -s $4 ]]
case "$scenario" in
    invalid) exit 1 ;;
    mismatch) echo '256 different test (ED25519)' ;;
    *) printf '256 %s test (ED25519)\n' "$pin" ;;
esac
FAKE
cat > "$fixture/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
set -eu
touch "$fixture/ssh-called"
args=("$@")
[[ ${args[-1]} == 'id -un' && ${args[-2]} == "$host" && ${args[-3]} == -- ]]
while [[ $1 != -- ]]; do
    case "$1" in
        -F) [[ $2 == /dev/null ]]; shift 2 ;;
        -p) [[ $2 == "$port" ]]; shift 2 ;;
        -l) [[ $2 == "$login" ]]; shift 2 ;;
        -i) [[ $2 == "$fixture/inputs/identity with spaces" ]]; shift 2 ;;
        -o) case "$2" in UserKnownHostsFile=*) known=${2#*=}; [[ -s $known ]];; esac; shift 2 ;;
        -T|-n|-a|-x) shift ;;
        *) exit 1 ;;
    esac
done
[[ $# == 3 && -n ${known:-} ]]
for required in StrictHostKeyChecking=yes BatchMode=yes IdentityAgent=none IdentitiesOnly=yes \
    PreferredAuthentications=publickey PasswordAuthentication=no KbdInteractiveAuthentication=no \
    HostKeyAlgorithms=ssh-ed25519 ClearAllForwardings=yes ControlPath=none; do
    found=false
    for arg in "${args[@]}"; do if [[ $arg == "$required" ]]; then found=true; fi; done
    "$found"
done
case "$scenario" in
    ssherror) exit 255 ;;
    wronglogin) echo other ;;
    extrareply) printf '%s\n\n' "$login" ;;
    *) echo "$login" ;;
esac
FAKE
chmod +x "$fixture/bin/"*
check() {
    local expected=$1 called=$2 rc=0
    shift 2
    rm -f "$fixture/ssh-called"
    bash "$helper" "$@" > "$fixture/output" 2>&1 || rc=$?
    [[ $rc == "$expected" ]] || { cat "$fixture/output"; exit 1; }
    if [[ -e "$fixture/ssh-called" ]]; then [[ $called == yes ]]; else [[ $called == no ]]; fi
    printf 'PASS %s (%s)\n' "$scenario" "$rc"
}
export scenario
args=("$host" "$port" "$login" "$fixture/inputs/identity with spaces" "$pin")
scenario=ok; check 0 yes "${args[@]}"
for scenario in empty scanerror extra wronghost badtype invalid mismatch; do check 1 no "${args[@]}"; done
for scenario in ssherror wronglogin extrareply; do check 1 yes "${args[@]}"; done
scenario=trailing-command; check 2 no "${args[@]}" 'anything'
scenario=bad-port; check 1 no "$host" 65536 "$login" "${args[@]:3}"
scenario=bad-host; check 1 no '-option' "${args[@]:1}"
scenario=missing-identity; check 1 no "$host" "$port" "$login" "$fixture/missing" "$pin"
scenario=bad-pin; check 1 no "${args[@]:0:4}" invalid
scenario=default-port; port=22; check 0 yes "$host" "$port" "${args[@]:2}"
