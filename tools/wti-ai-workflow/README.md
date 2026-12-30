---
status: DRAFT
teams: [agent]
roles: [agent]
verification:
  - "gradle -p tools/wti-ai-workflow test jar"
---

# Headless workflow validation

This standalone Java 17 library checks proposed worker actions. It has no
persistent store, network listener, launcher, key material or grant mechanism.
Run the verification command above from the repository root with Gradle 8.9
and jq available for the test suite. The runtime uses Gson. The distribution
built by `gradle -p tools/wti-ai-workflow installDist` also includes a
discovery-only stdio adapter.

## Session contract

Create one `WorkflowMcp(enrolledSeat, verifier, lookup)` per authenticated
connection. Call `handle(originalFrame, detachedProof)` serially. The host
checks request size and transport authentication at ingress before decoding
and passes the original UTF-8 text.
The library caps frames at 16,384 UTF-16 code units and nesting at 24.
JSON-RPC IDs are strings or integers and are returned to the caller.
A null response indicates a notification.

The host supplies the enrolled seat from its authenticated transport.
`SeatVerifier.verifyAndConsume` must verify that seat, the signed single-use
nonce and the exact request together, with atomic replay protection across
sessions. A verifier failure denies the call before lookup. Tests use a
synthetic verifier to exercise this contract. No signature algorithm, key
provisioning or transport authentication is implemented here.

Negotiate MCP 2025-06-18 or 2025-11-25 with `initialize` and
`notifications/initialized`. Both modes support `ping`, `tools/list` and
`tools/call`. The stdio adapter accepts no arguments and offers only
`orchestration_status`. The bound library session also offers
`workflow_validate`. An example request follows.

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workflow_validate","arguments":{"action":"Evidence","questId":"example","attemptId":"a1","generation":2,"outcomeRev":3,"receiptId":"r1"}}}
```

All actions require the current quest, attempt, generation and outcome revision.
The caller cannot provide a seat, proof row, completion status or ref observation.

| Action | Host phase | Additional argument | Check |
| --- | --- | --- | --- |
| Start | READY | None | Current admission and matching ref |
| Evidence | STARTED | receiptId | Host-verified receipt matches the admitted turn and criterion |
| Complete | STARTED | None | Every criterion already has a valid accepted receipt |
| Block | STARTED | reason | Nonblank text up to 1,024 code points |

`WorkflowValidation.Lookup` authorizes the requested operation's scope and
returns the actual attempt ID, phase and protected input from a consistent
host snapshot. An unavailable or unauthorized lookup fails closed. For all
actions supply `state`, `observed` and `admission`. For Evidence add
`evidence` resolved independently from the receipt ID. See the synthetic
`Fixtures.input()` for the full object shape. Only the validation decision
and status appear in tool content. A successful preview never writes state.
Before applying a change, the host must atomically recheck authorization,
attempt, phase, generation, evidence and a fresh observation of the ref and
head. If the observed ref or head differs from the expected value, quarantine
the outcome and leave the action unapplied.

## Host operations

Use `WorkflowMcp.withHost(enrolledSeat, verifier, host)` to opt in. The
lookup-only constructor and the stdio adapter never expose these operations.

- `workflow_apply` accepts the same actions and arguments as the preview.
  The library passes the verified seat, parsed command and exact checked
  snapshot to `WorkflowHost.commit` only on a valid decision. The host
  must atomically recheck authorization and current state, deduplicate
  retries and confirm persistence. Only a confirmed receipt adds
  `committed: true` and the host's `lastActivityAt` to the response.
  A missing or invalid receipt or a host exception returns JSON-RPC
  error `-32001`. Reconcile an uncertain outcome with the host before
  retrying. The library never repeats the call. For an explicit Evidence
  retry with status `already_recorded`, the host must confirm the original
  receipt without changing the outcome revision or activity time.
- `workflow_list_ready` takes no arguments. The host returns only the
  authenticated seat's ready attempts. The `items` array contains the first
  64 attempts at most, in host order, with quest ID, attempt ID, generation,
  outcome revision and `lastActivityAt`. The boolean `truncated` is true
  only when more attempts were returned by the host. A mismatched seat or
  malformed item anywhere in the host list fails the entire response.
  Both tools report host activity times in epoch milliseconds.

## Protected outcome policy

`OutcomeV2.reconcile` accepts a JSON object with state and a fresh ref
observation. `OutcomeV2.record` additionally expects the host admission
and verified evidence. Both return JSON with the decision, candidate state,
pending criteria and parent status. Only a `recorded` result proposes a
state change. Retries, conflicting receipts and stale admissions preserve
the prior state. A moved ref quarantines the outcome. The host must handle
quarantine before accepting another action.

The protocol framing is adapted from #12 at `fe1ebdbd67cf`. The tests execute
the unmodified outcome-v2 policy from #13 at `60c393acbacf` as a reference
against the Java implementation. The policy fixture stays outside the runtime JAR.
