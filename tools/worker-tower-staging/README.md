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
(stock launcher, gate and runner; the fixture requires a bound close receipt); #5 `9cd69075e0ecd2f0c9082d30a99a8bdd2205cd80`
(fixed stand-in worker), #8 `126dd00ccfd8a2ff8fdfec687582cf0b624329ab`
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

In the **already authorized local wti-bot context**, replace the placeholders
with the approved local archive and independent SHA, and retain the receipt:

```bash
set -euo pipefail
test "$(id -un)" = wti-bot
uid=$(id -u)
bot_home=$(getent passwd "$uid" | cut -d: -f6)
archive=/absolute/verified/stand-in.oci.tar
archive_sha=SET_FROM_APPROVED_IMAGE_RECEIPT
digest=sha256:19cc33039ba84807805d5f8f943e5c18bd587d58461278e104c5c4aacc1fe277
sha=${digest#sha256:}
[[ $archive_sha =~ ^[0-9a-f]{64}$ && -f $archive && ! -L $archive ]]
printf '%s  %s\n' "$archive_sha" "$archive" | sha256sum --strict -c -
tar -xOf "$archive" index.json | jq -e --arg d "$digest" '
  .manifests|length==1 and .[0].digest==$d
' >/dev/null
test "$(tar -xOf "$archive" "blobs/sha256/$sha" | sha256sum | cut -d' ' -f1)" = "$sha"
p() {
  env -i PATH=/usr/bin:/bin LC_ALL=C HOME="$bot_home" XDG_RUNTIME_DIR="/run/user/$uid" \
    timeout -k 2s 120s /usr/bin/podman --remote=false "$@"
}
test "$(p info --format '{{.Host.Security.Rootless}}')" = true
containers=$(p ps -a -q)
test -z "$containers"
if p image exists "localhost/wtibot-worker-stand-in@$digest"; then
  echo 'Existing image: stop and let Sys verify provenance.' >&2
  exit 1
else
  test "$?" = 1
fi
p load --input "$archive"
p image inspect "localhost/wtibot-worker-stand-in@$digest" |
  jq -e --arg d "$digest" 'length==1 and (.[0].Digest==$d and ((.[0].Config.Volumes//{})|length==0))' >/dev/null
```

If import did not preserve the exact digest/name mapping, stop. Never use
a different identifier to make the launcher start.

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
