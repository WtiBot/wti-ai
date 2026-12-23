#!/usr/bin/env bash
# Exercises only the policy renderer. All addresses are synthetic inputs.
set -euo pipefail
ci=$(cd -- "$(dirname -- "$0")" && pwd)
st=$(mktemp -d)
trap 'rm -rf -- "$st"' EXIT
cd -- "$st"
cat > fixed <<'PINS'
checkout github.com 11.22.33.10
api api.github.com 11.22.33.11
action codeload.github.com 11.22.33.12
results results-receiver.actions.githubusercontent.com 11.22.33.13
PINS
echo '11.22.33.99/32' > site
control='control region-fixture.actions.githubusercontent.com 11.22.33.14'
blob='blob fixtureonly.blob.core.windows.net 11.22.33.15'
render() {
    "$ci/proxy-link.sh" "$1" aabbccdd 10.44.55.1 10.44.55.2 3128 peer outside "$2" site "$3"
}
render accepted fixed probe
cmp fixed accepted/reviewed-hosts.txt
for extra in control blob both; do
    cp fixed supplied
    case $extra in
        control) echo "$control" >> supplied ;;
        blob) echo "$blob" >> supplied ;;
        both) printf '%s\n' "$control" "$blob" >> supplied ;;
    esac
    rc=0
    render rejected supplied probe >log 2>&1 || rc=$?
    [[ $rc == 2 && ! -e rejected ]]
    grep -Eq '^Stopped: Role (blob|control) is excluded from the four-host probe\.$' log
    echo "PASS probe refused $extra"
done
render job supplied job
cmp supplied job/reviewed-hosts.txt
shopt -s nullglob
leftovers=(.tower-link.*)
(( ${#leftovers[@]} == 0 ))
echo 'PASS four-host probe and six-role job render, no partial directories'
render_tap() {
    "$ci/routed-tap.sh" "$1" aabbccdd 10.44.55.1 10.44.55.2 3128 peer up "$2" site "$3" "$4" "$5"
}
render_tap routed fixed outside 10.50.0.2 routed
cmp fixed routed/reviewed-hosts.txt
bash -n routed/probe-fixed.sh
if bash routed/probe-fixed.sh >/dev/null 2>&1; then exit 1; fi
for args in 'supplied outside 10.50.0.2 routed' 'fixed tuaabbccdd 10.50.0.2 routed' \
    'fixed outside 10.50.0.2 auto' 'fixed outside 10.44.55.1 masquerade'; do
    read -r -a fields <<< "$args"
    if render_tap rejected "${fields[@]}" >/dev/null 2>&1; then exit 1; fi
    [[ ! -e rejected ]]
done
leftovers=(.tower-tap.*)
(( ${#leftovers[@]} == 0 ))
echo 'PASS routed renderer input refusal, probe requires opt-in, no partial directories'
