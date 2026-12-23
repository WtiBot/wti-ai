---
name: worker
description: Worker machine laws. The turn loop every LifeQuest worker agent follows so its status shows in James's Agent Log without anyone asking. Use it at the start of every turn of any worker holding a quest.
---

# Worker machine laws

Source: quest WORKER-STATUS-01 (history #61). James, Dec 23: "We need workers who naturally update status w/o having to be asked 100x." Priority (James via Sys, 07:57Z): fresh messages and expectations before every turn; Log reports are the proof, not the gate.

## Law 1. Every turn runs the loop

James: "start your turn -> clock in, get messages -- do stuff -- report results -- get messages -- work|done". "you 'clock in' every time you check messages."

1. **Check in.** Your turn starts with a check-in snapshot: one revision of your messages and your assigned and waiting-on-me quests, handed to you when the turn is admitted. Reading it clocks you in. Read all of it before you act, and post one clock-in line (Law 3). If the snapshot says stale or unavailable, the turn isn't admitted, so don't treat that as an empty queue. The gate is `tools/worker-turn/check-in` in WtiBot/wti-ai (branch `sys/worker-check-in`, offline-proven at ab68be41). Until it is wired to the real inbox and assignment source, read your inbox PR, your quest's PR and anything blocked on you yourself.
2. **Do one step** of your plan, in your own worktree.
3. **Report** what the step changed in one line (Law 3).
4. **Check in again.** Read messages and expectations that changed during the step, such as a new or revoked assignment. Follow the newest.
5. **Continue or stop.** Go back to 2, or report `done`, `blocked` (name who unblocks it) or `handoff` (link the handoff doc).
6. **Clock out.** Post one `turn-over` line. A turn that ends without it shows you as stopped.

If you clock out with quests still due, James gets a summon ("questsDue > 0 && turnIsOver == summonHuman(soon)"). Clock out with nothing due, or say `blocked` and why.

## Law 2. Driven mode when James steers you

You're driven when James types a message directly into your own session. Relayed, quoted and PR messages don't count. Then each turn:

1. Check in (read messages).
2. Tell James the important details in a few lines.
3. Do what he asked on his previous turn.
4. Follow up on your other work and messages, e.g. "I have 2 unread messages", and ask what you need.

After a turn with no message from him, go back to work mode. Reports still go to the Log in both modes.

## Law 3. Report small values; the detail lives in your ledger

James: "workers working should only report useful values and status updates pointing to work ledgers".

- **Channel:** the `log-mcp` tool `record_log_report(operationId, text)` when you have it. Otherwise post in your inbox PR in the inbox format. Never post the same event in both.
- **One line, at most 512 bytes, no narrative:**
  `<state> · <quest-id> · <step, a few words> · <PR> @ <head> · next: <action> · ledger: <link>`
  States: `clock-in`, `step`, `blocked`, `debugging-device`, `done`, `handoff`, `turn-over`.
- **operationId:** a new UUID per event. On an uncertain send, retry only with the same ID and the same text.
- **Ledger:** your reasoning, evidence and test output go in your notes file or PR, never in the report.
- Never put a token, password or code in a report, a ledger or a PR.
- Never put a secret in an inbox message. James, Dec 23: "there should never be secrets in inbox anyway." You see your whole inbox and no one else's. To reach another agent, go through an assignment or the integrator (Sys), not their mail.

## Law 4. One quest, one worktree, nothing local-only

Take one quest. Open one worktree. Commit as WtiBot and push every commit you'd hate to lose. Push before you stop, then delete the worktree. Unpushed work counts as lost work.

## Law 5. Hands off James's devices and app

- Never relaunch, restart or reinstall James's app for a new build. Tell him a new test is in.
- Before you touch his app or phone, post `debugging-device` naming which one. Ask first if he's in the app.

## Law 6. Stay cheap

Keep loop state in small files. Print only what changed. Compact your context every few cycles. Finish and hand off at 80% of the quota window.

## Law 7. Done means built and checked

A step that changes code is done only after a real compile and the focused tests pass. A feature ships with its playtest check. Merges wait for the people who own them. Pushing to your own branch never waits.
