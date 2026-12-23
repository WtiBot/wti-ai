---
status: DRAFT
teams: [agent]
roles: [agent]
verification:
  - 'tools/worker-turn-smoke/run --synthetic'
---

# Synthetic Engineering worker turn

Run on Linux from a reviewed checkout with Bash, jq, util-linux and coreutils:

    tools/worker-turn-smoke/run --synthetic

No installs, services, network, model, account, credentials, board, or enrollment.
The harness uses the unchanged public `tools/worker-turn/check-in` from
`jxn/main` at `9747af97e2ddeb6ed744a89a2fb637d89eafbe39`. It implements
its host protocol in private scratch files and removes only that scratch on exit.
The draft launcher and container runner were reviewed at WtiBot/wti-ai #1
`adeda99f5847dd8a52ba593db1e423fa98c609b7`; they are not called. Their
root-owned installation and real Podman lifecycle are separate acceptance checks.

The synthetic source includes unrelated assignments and mail. The public gate
checks the scoped snapshot and the fixture atomically admits a single turn.
The stand-in consumes only that snapshot. For its success case, the host
requires the disposable capsule to be removed before confirming clock-out.
Then the reporter opens a real local newline-delimited JSON-RPC stdio session
with a minimal MCP fixture (initialize, initialized, tools/list, tools/call).
The only tool supports a fixed synthetic Log destination, one append, exact
operation replay, and rejection of a changed payload. The harness reads the
saved receipt back independently. The failure path keeps a capsule to simulate
unknown cleanup; the host refuses clock-out, records unresolved and refuses
the next turn without logging. The landed gate returns 75 for both rejected
check-in and unconfirmed clock-out, so this check uses host state to distinguish
them. The newer PR contract uses distinct statuses.

This is a real fixture stdio exchange, not the LifeQuest MCP adapter or an
Engineering deployment. The capsule is a file lifecycle, not a container or
worker isolation proof. Fixture state, snapshots, receipts and log lines are
all synthetic and remain local; its reporter, host and worker are not reusable
production components.
