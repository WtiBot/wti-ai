---
status: DRAFT
teams: []
roles: [agent]
authors: [JamesXNelson]
lastUpdated: "2026-12-23T15:00:00Z"
---

# Dispatcher lifecycle to Engineering Log

The bridge emits a fixed-format reporting event **after** a trusted dispatcher
or reconciler has verified the lifecycle action. It runs as a separate host-side
call, outside the worker/container. It does not enroll workers, run a worker,
close a turn, grant access, or store local lifecycle state.

```bash
./emit /trusted/engineering-binding.json /trusted/engineering-log-reporter < durable-receipt.json
```

Both paths and all ancestors must be dispatcher-controlled and not writable by
workers or CI job code. The bridge also rejects symlink leaf files and files
writable by group/other, or owned by someone other than root or its caller.
Do not expose the bridge, its inputs, or the reporter mount/socket to workers.
Use the reporter reviewed in LifeQuest #43 behind an operator-owned executable
wrapper pinned to the same Engineering principal, board and Log; the bridge
cannot prove that configuration just from a file name. The wrapper takes MCP
JSON-RPC on stdin, returns MCP JSON-RPC on stdout, and obtains credentials
privately after it starts (the bridge strips environment and inherited
descriptors). Never pass tokens in command arguments, receipts, or worker env.
No auth token, endpoint, or free-form worker text belongs in the binding.

For the first Engineering rehearsal, run the bridge and pin the reporter
credential on MSI, alongside its existing loopback-only Engineering server.
Only typed, verified receipt data travels from Tower on the existing
MSI-initiated restricted SSH route. This bridge does not establish the SSH
session, expose the LifeQuest endpoint, forward ports, or move credentials.

Binding fields, all mandatory: `boardKind` (must be `engineering`), `boardId`,
`logId`, `workerId`, and `enrollmentId` (stable UUID for **this** enrollment).
The receipt must repeat those exact five fields and supply all of the following:

| action | confirmed | runId / turnId / revision | snapshotSha256 | cleanup | exitCode |
| --- | --- | --- | --- | --- | --- |
| enroll | true, after durable enrollment | null / null / null | null | null | null |
| admission | true, after validated durable admission | launcher run ID / UUID / safe ID | lowercase SHA-256 | null | null |
| synthetic.progress | true, after the trusted fixture observer confirms the fixed first step | launcher run ID / UUID / safe ID | lowercase SHA-256 | null | null |
| clock-out | whether authoritative close is confirmed | launcher run ID / UUID / safe ID | null | `confirmed` or `unknown` | integer 0–255 |

A launcher run ID may be a UUID or the stock form `<worker>-YYYYMMDDtHHMMSSz-<8 lowercase hex>`, with the exact bound worker prefix.
Safe IDs are 1–80 ASCII letters, digits, periods, colons, underscores or
hyphens, and UUID letters are lowercase. Unknown fields and unsure
enroll/admission claims are refused before reporting. Failures of the worker
may still be closed legitimately; the Log says `clocked-out`, not `passed`, only
after both authoritative closure and cleanup are confirmed. A pending close or
unknown cleanup emits `unresolved`; a later verified close has its own event.
The launcher’s reserved uncertainty/refusal statuses (74–78) cannot be reported
as clean clock-out. There is no expel event until an authoritative confirmed
expel action exists in the dispatcher.

For WtiBot/wti-ai #1 at `4d94fcb5e3b3a6b873748ef3390746a2fff014ef`, attach
enrollment to the authority that commits enrollment; attach admission to the
confirmed, identity-matching durable `HOST admit` receipt. Attach clock-out
to authoritative host close plus verified cleanup, not the gate's observation
stream, worker output, or launcher exit alone. A failed close call stays
unresolved until reconciled. Report after the lifecycle transaction, never
inside it; reporting failures must not grant admission or undo committed state.
The #8 synthetic MCP smoke is separate and is not a live permission grant.

The bridge derives a stable UUID from scope, worker enrollment, turn and event
type. Retry only the **same receipt** on uncertain transport, using the same
recording target. A changed payload under the same operation ID is a conflict,
not a second event. The reporter provides deduplication within its durable
receipt retention, not an unconditional forever guarantee. Keep retries bounded
in the caller. Exit 0 means the reporter returned a matching recorded receipt;
exit 64 means invalid input/config; exit 75 means no valid reporter confirmation,
not proof nothing was written. Stdout contains only the operation ID on success.
Log text is labeled `Bot(Dispatcher)`, never asserted as a worker message;
the target's authenticated principal, not the label, establishes attribution.

Synthetic verification (requires Java, Gradle, Bash, jq, GNU coreutils and Linux):
`gradle -p tools/worker-log-bridge test`. Tests exercise the actual entry point
and a disposable echo/retention fixture, with no credentials or service traffic.

## Synthetic progress signal

For the disposable observation harness only, pipe the exact fixed observer
receipt into `synthetic-progress-receipt /trusted/verified-admission.json`,
then send its output through `emit`. The admission file must already have
been accepted by the dispatcher, not generated from worker output, and the
observation must come from the independently attested #5 fixture observer.
The caller must hold the verified admission and progress ordering across
the join and use the same exact target as the other lifecycle events.
The helper joins run, turn, worker and fixed quest, and the bridge chooses
the fixed report text. Worker transcripts, arbitrary messages and unverified
signals are not inputs. This is a synthetic path, not a production progress
grant, and the bridge cannot make a completed observation live again.
