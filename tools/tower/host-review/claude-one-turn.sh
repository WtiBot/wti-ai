#!/bin/bash
# Invoke from the trusted owner's shell. Authentication always belongs to native Claude Code.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin LC_ALL=C
hold() { printf 'HOLD %s\n' "$*" >&2; exit 2; }
[[ $# -ge 4 ]] || hold 'Usage: claude-one-turn.sh preflight|run CLI_PATH SIGNED_RELEASE_SHA256 PROFILE [--usage-credits-off]'
mode=$1
case "$mode:$#" in
    preflight:4) ;;
    run:5) [[ $5 == --usage-credits-off && ! -t 0 ]] || hold 'Confirm account usage credits are off and supply task text on stdin.' ;;
    *) hold 'Expected preflight, or run with --usage-credits-off and task text on stdin.' ;;
esac
[[ $EUID != 0 ]] || hold 'Use the ordinary host owner.'
seat=$(id -un)
[[ $seat != wti-ci && $seat != wti-bot ]] || hold 'A worker account cannot run this diagnostic.'
virt_rc=0
virt=$(systemd-detect-virt) || virt_rc=$?
[[ $virt_rc == 1 && $virt == none ]] || hold 'A trusted physical Linux host is required.'
home=$(getent passwd "$EUID" | cut -d: -f6)
[[ $home == /* && $home != / && $(stat -Lc '%u' "$home") == "$EUID" ]] || hold 'Cannot verify owner home.'
home_mode=$(stat -Lc %a "$home")
(( (8#$home_mode & 0022) == 0 )) || hold 'Owner home is writable by another account.'
profile=$(realpath -e -- "$4") || hold 'Missing native login profile.'
[[ $4 == "$profile" && ${profile%/*} == "$home" && -d $profile && $(stat -c '%u:%a' "$profile") == "$EUID:700" ]] ||
    hold 'Profile must be a canonical, owner-private direct child of the owner home.'
for f in /etc/claude-code/{managed-settings.json,managed-settings.d,managed-mcp.json,CLAUDE.md}; do
    [[ ! -e $f && ! -L $f ]] || hold 'Managed configuration requires separate review.'
done
[[ $2 == /* && -f $2 && -x $2 && $3 =~ ^[0-9a-f]{64}$ ]] || hold 'Supply an absolute executable path and the checksum from its verified release manifest.'
# Use the same open executable for the digest, capability check, auth and turn.
exec 9<"$2"
cli=/proc/self/fd/9
digest=$(sha256sum "$cli")
[[ ${digest%% *} == "$3" ]] || hold 'Executable digest mismatch.'

work=$(mktemp -d /tmp/claude-review.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
cd -- "$work"
native=(env -i PATH=/usr/bin:/bin LC_ALL=C HOME="$home" USER="$seat" CLAUDE_CONFIG_DIR="$profile"
    CLAUDE_CODE_SAFE_MODE=1 CLAUDE_CODE_DISABLE_ATTACHMENTS=1 CLAUDE_CODE_DISABLE_CLAUDE_MDS=1
    CLAUDE_CODE_DISABLE_ARTIFACT=1 ENABLE_CLAUDEAI_MCP_SERVERS=false CLAUDE_CODE_SKIP_PROMPT_HISTORY=1
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 DISABLE_AUTOUPDATER=1)
help=$(timeout -k 2 15 "${native[@]}" "$cli" --help </dev/null) || hold 'Could not read native CLI capabilities.'
# Some native releases hide --max-turns in help. Always pass it to the real invocation; CLI errors propagate.
for flag in --safe-mode --restricted --print --input-format --output-format --tools --strict-mcp-config --mcp-config \
    --disallowedTools --disable-slash-commands --no-session-persistence --permission-mode --settings --system-prompt --model; do
    grep -Fq -- "$flag" <<<"$help" || hold "Missing required capability $flag."
done
if ! timeout -k 2 20 "${native[@]}" "$cli" --safe-mode --restricted auth status </dev/null 2>/dev/null |
    jq -es --arg profile "$profile" 'length == 1 and (.[0] | .loggedIn == true and .authMethod == "claude.ai" and
        .apiProvider == "firstParty" and .subscriptionType == "pro" and .configDirectory == $profile)' >/dev/null; then
    hold 'Expected a native first-party Claude Pro login in the selected profile.'
fi
if [[ $mode == preflight ]]; then
    echo 'PASS verified executable, native first-party Pro login, required one-turn flags'
    exit 0
fi
# Stdin remains the original stream. No file reads, wrappers, prompts in argv, or saved transcript.
timeout -k 5 180 "${native[@]}" "$cli" --safe-mode --restricted --print --model sonnet --input-format text --output-format text \
    --max-turns 1 --no-session-persistence --tools '' --disallowedTools 'mcp__*' --strict-mcp-config \
    --mcp-config '{"mcpServers":{}}' --disable-slash-commands --permission-mode dontAsk \
    --settings '{"disableAllHooks":true,"disableClaudeAiConnectors":true,"enableArtifact":false,"forceLoginMethod":"claudeai"}' \
    --system-prompt 'Review the task supplied by the user.'
