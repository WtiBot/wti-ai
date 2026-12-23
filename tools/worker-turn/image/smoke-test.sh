#!/bin/bash
# Disposable smoke test for a built worker image, with container-runner's own isolation flags.
#   image/smoke-test.sh localhost/wtibot-worker-claude     (or -codex)
# Uses a throwaway temp folder and a stand-in CLI; no real credential, no network, no model call.
# Checks: the result word maps to 0/10/11 (none or junk -> 11), a snapshot for another turn is refused,
# the worker runs as the caller's uid (not root), and nothing is left behind (container gone, root
# filesystem read-only).
set -euo pipefail
image=${1:?usage: smoke-test.sh IMAGE}
# Run it as the launch account (sudo -u wti-bot ...), like the runner: as root, keep-id does not map
# the worker to the folder's owner, so the checks would not mean the same thing.
(( EUID != 0 )) || { echo 'run as the launch account (e.g. sudo -u wti-bot), not root' >&2; exit 2; }
cli=$(podman image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image" | sed -n 's/^WTIBOT_CLI=//p')
[[ $cli == claude || $cli == codex ]] || { echo "not a wtibot worker image: $image" >&2; exit 2; }
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -m 700 "$t/creds" "$t/work"
echo 'not-a-real-key' > "$t/creds/anthropic-api-key"; cp "$t/creds/anthropic-api-key" "$t/creds/openai-api-key"
printf '#!/bin/bash\ncat > /dev/null\necho "$FAKE_RESULT" > "$WTIBOT_RESULT"\nid -u > /work/uid\n! touch /usr/local/bin/probe 2>/dev/null\n' > "$t/fake"
chmod 755 "$t/fake"
turn=0f1e2d3c-4b5a-4968-8776-655443322110
snap() { printf '{"version":1,"workerId":"w1","runId":"r","turnId":"%s","revision":"%040d","checkedAt":1,"messages":[],"assignments":[],"waitingOnMe":[]}' "$1" 0; }
run() {
    podman run --rm -i --name "wtibot-smoke-$$" --userns=keep-id --user "$(id -u):$(id -g)" --cap-drop=ALL --security-opt=no-new-privileges \
        --network=none --pull=never --pids-limit=512 --memory=1g --read-only --tmpfs /tmp:rw,size=64m \
        -v "$t/creds:/run/wtibot/creds:ro" -v "$t/work:/work:rw" -w /work -v "$t/fake:/usr/local/bin/$cli:ro" \
        -e WTIBOT_WORKER=w1 -e WTIBOT_TURN="$turn" -e FAKE_RESULT="$1" "$image" > /dev/null 2>&1
}
fails=0
check() { if [[ $2 == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 (got $2, want $3)"; fails=$((fails + 1)); fi; }
for pair in turn-done:0 quest-done:10 blocked:11 junk:11 :11; do
    word=${pair%%:*} want=${pair##*:} rc=0
    snap "$turn" | run "$word" || rc=$?
    check "result '${word}' -> $want" "$rc" "$want"
done
rc=0; snap 11111111-2222-4333-8444-555555555555 | run turn-done || rc=$?
check 'snapshot for another turn is refused' "$rc" 1
check 'worker runs as the caller, not root' "$(cat "$t/work/uid")" "$(id -u)"
check 'no container left behind' "$(podman ps -a --filter "name=^wtibot-smoke-$$\$" -q | wc -l)" 0
(( fails == 0 )) && echo "all checks passed: $image" || { echo "$fails check(s) failed" >&2; exit 1; }
