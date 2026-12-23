---
status: DRAFT
teams: [agent]
roles: [agent]
---

# One native Claude Code review on Tower

Run this attended diagnostic from the ordinary owner's trusted physical Tower shell. The credential stays in the native client’s owner-only profile. The CI login, bot login, disposable guest and worker container are separate. A subscription login on another computer does not establish Tower authentication.

## Owner setup for a later approved session

Use a locally verified native Linux x64 Claude Code executable if one is already installed for the owner. Otherwise the owner can run the official native installer in their own shell. To retain the installer for inspection, save the current official script to a private temporary file, inspect it, and run `bash "$installer" stable`. The source is `https://claude.ai/install.sh`. No system package installation or new account is needed. [Anthropic installation guide](https://code.claude.com/docs/en/setup#install-claude-code)

Use the versioned native executable and the matching Anthropic-signed manifest. Verify its signature and release-key fingerprint using the official procedure. Set `CLI` to the absolute path of the versioned binary, normally `$HOME/.local/share/claude/versions/$VERSION`. Set `CLI_SHA` from the verified manifest. The comparison below must succeed before login. [Anthropic release verification](https://code.claude.com/docs/en/setup#verify-the-manifest-signature)

```bash
CLI_SHA=$(jq -er '.platforms["linux-x64"].checksum' manifest.json)
printf '%s  %s\n' "$CLI_SHA" "$CLI" | sha256sum --strict --check
```

For first login, choose a fresh profile directly under the owner home. Create it once, then run the verified CLI's browser subscription sign-in. For a subsequent session, use the existing private review profile. [Native login](https://code.claude.com/docs/en/authentication#log-in-to-claude-code)

```bash
PROFILE="$HOME/.claude-tower-review"
mkdir -m 700 -- "$PROFILE" &&
  env -i PATH=/usr/bin:/bin HOME="$HOME" CLAUDE_CONFIG_DIR="$PROFILE" \
    "$CLI" auth login
```

Choose the personal Claude Pro account. Keep the browser sign-in URL/code private. A preflight reads native CLI status and prints only a pass or hold. It checks the signed digest supplied by the operator, support for the needed flags, a first-party claude.ai Pro login, and the expected profile directory. Use the profile only for this review and keep the host owner's home and executable protected from worker accounts.

```bash
bash ./claude-one-turn.sh preflight "$CLI" "$CLI_SHA" "$PROFILE"
```

## One useful turn

The provider documents that subscription sign-in with `claude -p` draws on plan usage. Paid usage credits, when enabled, can continue after the plan limit. Before a run, check that **Usage credits are off** for this same account under Claude Settings → Usage. The `--usage-credits-off` argument records the operator's confirmation. Authentication status alone cannot verify the billing setting. If the setting is on or unknown, stop at preflight. [Plan usage](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan) · [Usage credits](https://support.claude.com/en/articles/12429409-manage-usage-credits-for-paid-claude-plans)

```bash
bash ./claude-one-turn.sh run "$CLI" "$CLI_SHA" "$PROFILE" --usage-credits-off <<'TASK'
Tower's zero-NIC guest verified four fixed GitHub HTTPS endpoints through pinned relays.
The guest had no direct IPv4 or IPv6 route, and its transient unit retired cleanly.
In two sentences, explain which evidence supports a connectivity claim and which
evidence is still needed before registering a disposable GitHub Actions runner.
TASK
```

The task is the user message. It travels over stdin. The wrapper supplies a fixed reviewer system instruction and runs from an empty, private scratch directory. It makes one text-mode invocation, limits it to one agent turn, disables file mentions, built-in tools, MCP, slash commands, artifacts and transcript persistence, and drops ambient keys, proxies and provider variables. The normal native subscription login is retained through safe mode. The run has a three-minute timeout and propagates CLI failure. Local transcript suppression does not change provider-side data retention. [CLI flags](https://code.claude.com/docs/en/cli-reference) · [Claude Code environment controls](https://code.claude.com/docs/en/env-vars)

This lane assumes a personal, unmanaged Linux host. It holds when local managed policy files are present. Run the mock acceptance with `bash ./test-claude-one-turn.sh` on a Linux development host with unprivileged user namespaces, bubblewrap and jq. The mock requires no Claude installation, login, or provider connectivity.
