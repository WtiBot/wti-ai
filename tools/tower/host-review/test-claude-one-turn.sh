#!/bin/bash
# Synthetic account, CLI, task and credentials in a namespace with no network.
set -euo pipefail
[[ $EUID != 0 ]] || exit 2
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
lab=$(mktemp -d)
trap 'rm -rf -- "$lab"' EXIT
mkdir -m 700 "$lab"/{profile,audit}
printf '%s\n' 'Review the two sums 2+3 and 4+5.' '@./private /help $(echo inert)' '' > "$lab/task"
cat >"$lab/detect" <<'EOF'
#!/bin/bash
if [[ $(cat /scenario) == virtual ]]; then echo kvm; exit 0; fi
echo none; exit 1
EOF
cat >"$lab/native" <<'EOF'
#!/bin/bash
set -eu
sc=$(cat /scenario)
[[ $PWD == /tmp/claude-review.* && -z $(ls -A) && $(stat -c %a .) == 700 ]]
[[ $USER == owner && $HOME == /owner && $CLAUDE_CONFIG_DIR == /owner/review ]]
[[ ! -v ANTHROPIC_API_KEY && ! -v CLAUDE_CODE_OAUTH_TOKEN && ! -v ANTHROPIC_BASE_URL && ! -v HTTPS_PROXY && ! -v CLAUDE_CODE_USE_BEDROCK ]]
[[ $ENABLE_CLAUDEAI_MCP_SERVERS == false && $CLAUDE_CODE_DISABLE_ARTIFACT == 1 && $CLAUDE_CODE_DISABLE_ATTACHMENTS == 1 ]]
case "$*" in
 --help)
  ! read -r -n1 x
  echo '--safe-mode --restricted --print --input-format --output-format --tools --strict-mcp-config --mcp-config --disallowedTools --disable-slash-commands --no-session-persistence --max-turns --permission-mode --system-prompt --model'
  if [[ $sc != old-cli ]]; then echo '--settings'; fi;;
 '--safe-mode --restricted auth status')
  ! read -r -n1 x
  a=claude.ai; p=firstParty; s=pro; d=/owner/review
  case $sc in api-key) a=api_key;; helper) a=api_key_helper;; token) a=oauth_token;; third) p=bedrock;; plan) s=team;; profile) d=/wrong;; logged-out) exit 1;; malformed) echo invalid; exit 0;; esac
  jq -nc --arg a "$a" --arg p "$p" --arg s "$s" --arg d "$d" '{loggedIn:true,authMethod:$a,apiProvider:$p,subscriptionType:$s,configDirectory:$d}';;
 *)
  expected=(--safe-mode --restricted --print --model sonnet --input-format text --output-format text --max-turns 1 --no-session-persistence
   --tools '' --disallowedTools 'mcp__*' --strict-mcp-config --mcp-config '{"mcpServers":{}}' --disable-slash-commands --permission-mode dontAsk
   --settings '{"disableAllHooks":true,"disableClaudeAiConnectors":true,"enableArtifact":false,"forceLoginMethod":"claudeai"}' --system-prompt 'Review the task supplied by the user.')
  [[ $# == ${#expected[@]} ]]
  for arg in "${expected[@]}"; do [[ $1 == "$arg" ]]; shift; done
  echo "$PWD" >>/audit/dirs
  cat >/audit/received
  [[ $sc != cli-error ]] || exit 19
  echo mock-review;;
esac
EOF
chmod 700 "$lab"/{detect,native}
sum=$(sha256sum "$lab/native"); sum=${sum%% *}
touch "$lab/managed"
for sc in preflight run repeat api-key helper token third plan profile logged-out malformed old-cli hash virtual denied-ci denied-bot managed no-attestation cli-error; do
 name=owner; digest=$sum; cmd=run; ack=(--usage-credits-off); binds=()
 case $sc in
 preflight) cmd=preflight; ack=();;
 no-attestation) ack=();;
 denied-ci) name=wti-ci;; denied-bot) name=wti-bot;; hash) digest=${sum//?/0};;
 managed) binds+=(--ro-bind "$lab/managed" /etc/claude-code/managed-mcp.json);;
 esac
 echo "$sc" >"$lab/scenario"
 printf '%s:x:%s:%s:fixture:/owner:/bin/bash\n' "$name" "$(id -u)" "$(id -g)" >"$lab/passwd"
 rm -f -- "$lab/audit/received"
 rc=0
 unshare -U --map-current-user -n bwrap --unshare-pid --die-with-parent --new-session --uid "$(id -u)" --gid "$(id -g)" \
  --clearenv --setenv PATH /usr/bin:/bin --setenv ANTHROPIC_API_KEY fake --setenv CLAUDE_CODE_OAUTH_TOKEN fake --setenv HTTPS_PROXY fake \
  --setenv ANTHROPIC_BASE_URL fake --setenv CLAUDE_CODE_USE_BEDROCK 1 --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
  --symlink usr/lib64 /lib64 --ro-bind "$lab/detect" /usr/bin/systemd-detect-virt --ro-bind "$lab/passwd" /etc/passwd \
  --bind "$lab" /owner --ro-bind "$lab/profile" /owner/review --ro-bind "$lab/native" /native --bind "$lab/audit" /audit \
  --ro-bind "$lab/scenario" /scenario --ro-bind "$src" /src --tmpfs /tmp --proc /proc --dev /dev "${binds[@]}" \
  -- /bin/bash -c 'r=0; bash /src/claude-one-turn.sh "$@" || r=$?; [[ -z $(ls -A /tmp) ]] || exit 73; exit "$r"' \
  test "$cmd" /native "$digest" /owner/review "${ack[@]}" < "$lab/task" >"$lab/result" 2>&1 || rc=$?
 case "$sc" in
 preflight) [[ $rc == 0 && ! -e $lab/audit/received ]]; grep -Fq 'PASS verified' "$lab/result";;
 run|repeat) [[ $rc == 0 ]]; cmp "$lab/task" "$lab/audit/received"; grep -Fxq mock-review "$lab/result";;
 cli-error) [[ $rc == 19 ]]; cmp "$lab/task" "$lab/audit/received";;
 *) [[ $rc == 2 && ! -e $lab/audit/received ]]; grep -q '^HOLD ' "$lab/result";;
 esac
 printf 'PASS %s rc=%s scratch retired\n' "$sc" "$rc"
done
[[ $(sort -u "$lab/audit/dirs" | wc -l) == 3 ]]
