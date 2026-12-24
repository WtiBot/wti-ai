---
status: DRAFT
teams: [agent]
roles: [agent]
authors: [JamesXNelson]
lastUpdated: "2026-12-23T16:00:00Z"
---

# One credential-free turn on the Tower

**Review only.** Sys and the Tower owner must approve the host and image before
running either command. No enrollment, board changes, model calls, credentials,
service, or automatic installation. The scripts use stock root-owned paths, not
a production path override. Never adopt an existing setup or unresolved run.

Source pins: WtiBot/wti-ai #1 `79e0ea814a785302f7385f6fab2083f950a28a4d`
(stock launcher, gate and runner; the fixture requires a bound close receipt); #5 `f0d0e40cd8736b2f1ec3d1869b7ca4fa0fad6b49`
(volume-free stand-in worker), #8 `126dd00ccfd8a2ff8fdfec687582cf0b624329ab`
(synthetic HOST contract precedent); #10 `8b48e6a21446ad2a5dd5a27d85283aca6f0e6762`
(separate MSI reporter boundary, **not** invoked here). `REPORTER=-`.

## Before touching the host

1. Sys checks the exact approved single-image OCI archive and its separate,
   independently confirmed archive SHA-256 before transfer. A manifest hash
   is not the archive hash. No registry pull, retag, rebuild or fallback.
   Missing archive, independent checksum, exact compatible image, or literal
   local digest reference means **stop**.
2. Owner confirms a fresh launcher home (none of `/usr/bin/wtibot-launch`,
   `/usr/lib/wtibot`, `/etc/wtibot`, `/var/lib/wtibot` may already exist,
   including symlinks), no active or unresolved worker/job, and exclusive
   control of the trusted `wti-bot` seat. Its rootless runtime, home and vetted
   local Podman must already be ready. This fixture makes no account, runtime,
   network, or service changes.
3. Audit effective site/system/user Podman defaults: local engine only,
   no injected mounts, devices, volumes, hooks, sockets, secrets,
   credential helpers or proxies. Reject configuration writable by untrusted
   processes. Shell preflight does not prove all those settings. Keep #1's
   network none, pull never, rootless account, read-only root and mount
   restrictions unchanged. Stop on any failed invariant.

## Attended owner procedure

The owner can stream the verified, single-image local archive from the private
CI account to the worker-account importer on the same Tower, using the checked
out script and the approved absolute archive path:

```bash
set -o pipefail
sudo -H -u wti-ci -- cat -- /absolute/path/to/verified/stand-in.oci.tar |
  sudo -H -u wti-bot -- /bin/bash ./tools/worker-tower-staging/load-image
```

The source file never leaves the host. The helper requires the separate pinned
archive SHA-256 and exact intended image manifest before import. It refuses to
replace an existing local image name, to proceed when containers already exist,
or to report success on a missing digest or declared volume. The archive's
descriptor carries the intended name, so no retag is necessary. It starts
nothing and does not authorize the separate launcher setup.

When separately approved, the **root operator** runs
`tools/worker-tower-staging/prepare /absolute/path/to/verified/tools/worker-turn`
from reviewed source. It verifies the three stock script blobs, refuses any
existing host paths and stages only a synthetic worker with empty work and
credential directories. Partial staging is a stop; it never resets anything.
Once as **wti-bot** (not root), use
`tools/worker-tower-staging/launch-once`. It verifies the rootless account,
literal pin/config, pristine state, protected locks and empty containers,
then invokes the stock launcher.

## Required evidence and stopping rule

HOST reserves its only attempt on first revision request. The snapshot has
one fresh assignment, no inbox or waits. Admission locks and persists the
exact fixed-scope input digest before returning its matching ACK. The runner
must finish with exit 10, exact 29-byte log line (including newline)
`synthetic-add done result=42`, and exact runner container shown absent by
local Podman's existence check (exit 1). Every other admitted close outcome
stays unresolved; an interrupted HOST may leave a reserved/admitted receipt,
which also blocks rerun. The launch wrapper requires both a verified closed
HOST record and agreeing done registrar plus a final empty container query.
A launcher exit zero alone is **not** proof.

Preserve private `/var/lib/wtibot/tower-staging-synthetic/attempt.json`,
`/var/lib/wtibot/registrar/synthetic-worker.json`, and the bounded assigned
turn log. Do not alter accepts, clear locks or state, remove containers, or
retry; Sys owns reconciliation. This normal-completion test is not #1's
separate TERM-resistant timeout test or its production broker prerequisite.

`gradle -p tools/worker-tower-staging test` covers the fake-only host. It
rewrites only test-local path/account constants, never calls real Podman,
and cannot establish Tower acceptance.
