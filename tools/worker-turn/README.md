---
status: DRAFT
teams: [agent]
roles: [agent]
verification:
  - "Run the standalone Spock spec with Gradle (no product services)."
---

# Worker turn check-in

This is the WTI-AI host-side entry point for one worker turn. It has no service, assignment store, UI, worker grant or production launcher. Existing delivery tooling routes messages; a delivered message in the snapshot is not a worker ACK. The app, worker skill and report feed do not authorize turns.

```
check-in HOST RUNNER REPORTER|- WORKER RUN TURN REVISION MAX_AGE_SECONDS TURN_SECONDS
```

The trusted coordinator supplies these arguments and the current authoritative revision. HOST, RUNNER and optional REPORTER are absolute executables owned by the host account, installed in an operator-controlled boundary (including their parent directories). Never let the worker choose those paths or their arguments. RUNNER is a **trusted launcher**, not the worker binary: it must separately constrain the worker account, mount view and resources. The gate strips its environment and closes extra inherited descriptors before invoking it; that is not a substitute for OS isolation.

Host contract:

- `snapshot WORKER RUN TURN REVISION` is a **read-only** check-in preparation. From one current authenticated view return a single JSON object with `version:1`, `workerId`, `runId`, `turnId`, the immutable 40-hex `revision`, Unix seconds `checkedAt`, and three lists. `messages` contains `{id, recipientId, body}`; `assignments` contains `{questId, ownerId, summary, state}`; `waitingOnMe` contains `{questId, ownerId, waitingAgentId}`. The host derives scope from enrollment; the gate checks identity, time, fields and references, but is not a network authenticator. Empty lists are allowed only from a verified complete view; if anything is unavailable, return failure. No combining cached fragments or inferring authority from text. A waiting reason can't name a revoked or foreign assignment.
- `admit WORKER RUN TURN REVISION SNAPSHOT_SHA256` receives the validated snapshot on stdin. The host atomically compares it to current authorization, assignment/message generation and freshness, and records this once with `lastSeen` **only on successful admission**. Return the exact `{admitted:true, workerId, runId, turnId, revision, snapshotSha256}` receipt. A refused/missing/stale snapshot never reaches the runner. A lost admission receipt is uncertain: stop, and reconcile that exact turn with the host, do not create another admission automatically.
- RUNNER gets the validated snapshot on stdin before the model can run; the environment contains no host credentials. Treat snapshot text as data. The host gets `clock-out WORKER RUN TURN REVISION EXIT_CODE` when the bounded runner returns or is terminated by its deadline. Unconfirmed close is a visible block. Host-side leases/recovery must cover host crashes; this script does not run a heartbeat or infer completion from a worker report.
- Optional REPORTER receives TURN as argument and one concise observation line on stdin, independent of admission and lastSeen. A per-turn operation ID enables exact retry on the existing Log tool. Logging failure does not admit or undo a turn. A reporter must never broaden the worker's scope.

The isolated Spock tests prove an A-to-B revision change with the revoked task and old message excluded, stale/missing/foreign input blocked without execution or lastSeen, admission and lifecycle/report failures kept distinct, host environment/extra FD not passed, and bounded runner deadlines. Run `gradle -p tools/worker-turn test`. An optional test with `WTI_TEST_LOG_MCP` set to the absolute path of an already verified local Log MCP runner uses a fake transport exclusively: no live server or grant. Production still needs a separately reviewed host implementation with a verified own-assignment/inbox read, atomic admission and isolation. Do not install or use the fixtures as a production launcher.

## Opt-in outcome policy (version 2)

The nine-argument invocation stays on v1. A **trusted coordinator** opts a turn into v2 by passing a tenth argument, `--outcome-v2`, with `outcome-v2.jq` installed beside `check-in` in the protected host directory. An opt-in turn rejects a v1 snapshot instead of silently downgrading. The host commands, admission receipt, exact snapshot hashing, runner confinement and clock-out protocol are unchanged. Clock-out never closes the quest. Each v2 assignment adds `outcome` with these exact fields:

- `outcomeRev`: positive, immutable requirement revision; changing criteria means a new revision.
- `acceptanceIds`: 1–128 distinct `{id, proofKinds}` criteria. An ID is satisfied only by one of its exact allowed proof kinds (not a string or numeric rank comparison). `visible-desktop` and `signed-device` must not be used interchangeably.
- `generation`: positive admitted writer generation.
- `expectedRef` and `expectedHead`: protected branch ref and full nonzero 40-hex head.

Before calling `admit`, v2 requires a nonzero full 40-hex snapshot revision, exact scalar identifiers (without trailing newline), and each waiting quest ID must equal a listed assignment ID. The existing v1 matching and wire format are unchanged.

The parent state and receipts must remain **protected host state**. The pure jq module contains no database, listener, authentication, launcher or writes. For a prospective successor, use `reconcile_outcome` with `{state, observed}`: `state` contains `questId`, the persisted `contract` of the above shape, and previously admitted `accepted` proof rows; `observed` is the host's fresh authenticated `{ref, head}` read. A mismatch yields `quarantined_unexpected_head`, never a new expected head. The real host must stop admission and record/route the quarantine. Retry a missing or malformed authoritative read fail-closed; never guess or substitute a worker-supplied ref. Check again at privileged transitions: a locally atomic state update cannot lock an external Git ref.

The proposed protected `record-outcome` hook passes `{state, observed, admission, evidence}` to `record_outcome`. Independently resolve the real admitted turn and verified durable receipt before invoking the filter; **do not pass through worker JSON**, claims of proof, or remote observations a worker supplies. Admission binds worker/run/turn/revision/snapshot digest, quest, outcome revision, writer generation, expected ref and head. Evidence contains the bound admission plus a proof row: `{outcomeRev,generation,expectedRef,expectedHead,acceptanceId,proofKind,receiptId}`. Check the caller's existing authorization and current generation under the same compare-and-set as the state update. Only `result: recorded` changes state; identical same-generation retry is harmless, conflicts and stale requests never mutate it. Already accepted receipts survive a writer handoff at the same requirement revision and ref/head; changing either pin requires fresh evidence for that contract. Closure is calculated, not written by an exit code or an arbitrary worker status: it is complete only with every required criterion accepted; a ref mismatch produces quarantine rather than completion.

`WorkerOutcomeV2Spec` uses the real `check-in` plus a **test-only** locked-file host fixture with test-owned verified proof rows and ref observations. It tests separate desktop/device receipts, reassignment without discarding already accepted evidence, stale and wrong-kind/pin rejection, fail-closed opt-in, and quarantine of an unreceipted branch advance before a successor runs. Run with the existing `gradle -p tools/worker-turn test`. This repository still does not ship the production HOST, receipt verifier, authority store or deployment. The fixture does not provide production authorization, branch protection, blocker delivery or ACK handling.
