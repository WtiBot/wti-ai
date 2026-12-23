# Disposable host observation test

From the checkout root on Linux with Bash, jq and GNU coreutils run

```bash
timeout 35 bash tools/worker-image/observation/test-observe
```

A timeout or any nonzero test exit fails the proof. The test uses a local
Bash fixture, mock admission and mock digest. A separate reader checks the
exact fake receipt after 15 seconds and confirms the original PID and start
ticks are still live. The fixture must then exit 10. This proves local
ordering only. No OCI identity, board delivery or dispatcher event is tested.

## Test harness boundary

Invoke `bash /trusted/path/observe RUN TURN EXPECTED_SHA256` under a two-second
timeout with a clean environment and a trusted private runs directory already
selected as cwd. No arbitrary log path is accepted. Only the harness may
create or replace directory entries. Its owner must be trusted, including
other processes of the same UID. The fixture has no filesystem access to
this directory in an isolated setup. The local simulation assumes cooperative
processes and does not enforce that isolation.

The harness must independently pin the reviewed image digest and attest the
running fixture's digest and admission before atomically publishing `current`.
Neither comes from worker text. Use one LF-terminated line with single spaces

```text
admitted-running synthetic-worker synthetic-add RUN TURN OBSERVED_SHA256 DEADLINE PID START_TICKS DEVICE:INODE
```

Both digests use sha256 followed by a colon and 64 lowercase hex digits.
Use a fresh launcher-format run and UUID per turn, a Unix expiry within 30
seconds, the live Bash fixture's Linux PID and start ticks, and the identity
of its new exclusive RUN.TURN.log. Replace the admission when finished.
The directory must be 0700 and both files singly linked, owner-only 0600.

Call once the complete first line is available. Only the literal marker
including LF qualifies. The adapter checks liveness again after claiming
the turn and writes one synthetic.progress JSON operation to a fake sink.
Exit 75 means unverified or already claimed. Treat every error or lost
receipt as unverified. Never clear a claim to retry an uncertain handoff.
A claim limits attempts and cannot guarantee delivery. Keep dispatcher
receipts, the stock one-line staging host and production reporting separate.
