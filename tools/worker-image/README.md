---
status: DRAFT
teams: [agent]
roles: [agent]
verification:
  - "tools/worker-image/smoke"
---

# Synthetic worker build

On a trusted Linux workstation with local rootless Podman, review the
Containerfile and the literal fixture in the script. From the checkout root run

```bash
tools/worker-image/smoke
```

Use GNU timeout and a trusted Podman configuration without injected mounts,
hooks or secrets. Before start the script rejects every mount shown in
Podman inspect (.Mounts). This and the socket checks cannot detect all
runtime defaults or hook changes. Use only for an attended synthetic smoke.
Only the recipe and an empty build context are needed. The build may pull
from Docker Hub. The disposable container runs as gradle without networking,
requested host binds, engine sockets or forwarded proxy variables. It runs the built-in
Java plugin offline, then checks the compiled program's output on Java 21.
No external input, launcher, board, agent account or model is involved.

The script prints a random name before creation. A lost create reply triggers
up to three bounded lookups by name with a separate ownership label. Only
a matching full ID can be removed. If ownership remains uncertain, check
the printed name manually before retrying. Each cleanup call has a ten-second
timeout with two seconds for forced termination.

Expect exit zero, "Synthetic Java build passed" and "Verified removal" for
the same full ID printed at start. The script stops and removes that ID even
on fixture failure. Only exit 1 from Podman's existence query proves absence.
Image layers stay cached. If interrupted by a host crash or SIGKILL, the
180-second sleep limits runtime but removal needs a manual check of the
recorded ID. Never prune unrelated containers.

## Toolchain and optional targets

At fork revision 9747af9, tools/worker-turn/build.gradle uses Groovy 3.0.25,
Spock 2.4 for Groovy 3 and JUnit Platform. There is no wrapper or declared
Java toolchain. Gradle 8.14.3 with JDK 21 is a compatibility choice for that
Groovy generation. The offline proof does not resolve or test Spock.

The optional stages add Node 22.22.2 and npm from the official slim image,
then one exact CLI package per target. Both upstream image indexes are
digest pinned. npm registry access is required and transitive packages are
not locked. Build each optional layer separately after the base proof.

```bash
(
  set -eu
  context=$(mktemp -d)
  trap 'rmdir "$context"' EXIT
  for target in codex claude; do
    podman --remote=false build --http-proxy=false --target "$target" \
      -f - "$context" < tools/worker-image/Containerfile
  done
)
```

Each CLI layer checks its own version during build. This does not authenticate
or exercise a model turn. Production launch, credential delivery, dependency
caching and network policy are separate review work.

## One synthetic turn

The optional `stand-in` target starts from the same build stage and copies
from a fresh scratch image config and copies the pinned build filesystem, static jq and Bash
fixture. The Gradle base volume is not inherited. It has no provider CLI layer. Run the local contract checks with
`tools/worker-image/test-stand-in` (Bash and jq). Build on a trusted rootless
Podman host from the checkout root with a context containing just the script.

```bash
(
  set -eu
  context=$(mktemp -d)
  trap 'rm -f "$context/stand-in"; rmdir "$context"' EXIT
  install -m 0555 tools/worker-image/stand-in "$context/stand-in"
  podman --remote=false build --network=none --http-proxy=false --target stand-in \
    -t localhost/wtibot-worker-stand-in -f - "$context" < tools/worker-image/Containerfile
)
```

Launcher #1 at 4d94fcb supplies WTIBOT_WORKER and WTIBOT_TURN and passes
one validated, quest-filtered snapshot on stdin. For an attended synthetic
test use worker `synthetic-worker`, quest `synthetic-add`, an empty wait list,
empty credential and work directories, NETWORK=none and the reviewed local
image by manifest digest. The fixture never reads either mount. It accepts
at most 262144 bytes, checks the exact worker, turn UUID and single owned
quest, then writes only `synthetic-add done result=42` to the runner log and
exits 10 (done, launcher exits 0). A mismatch exits 11 (blocked) silently.
The gate remains responsible for admission, schema, revision and freshness.
No board, model, credential or extra turn is involved.

For an isolated image check after build, use the canned snapshot below.
Its timestamp is intentionally stale for the real gate. This checks the
image entry point only. Expect the fixed line and container exit 10.

```bash
(
  set -eu
  rc=0
  tools/worker-image/test-stand-in --fixture |
    podman --remote=false run --rm -i --network=none --http-proxy=false --pull=never \
      --read-only --image-volume=ignore --cap-drop=all --security-opt=no-new-privileges \
      --userns=keep-id --user "$(id -u):$(id -g)" -w /work \
      -e WTIBOT_WORKER=synthetic-worker -e WTIBOT_TURN=11111111-1111-4111-8111-111111111111 \
      localhost/wtibot-worker-stand-in || rc=$?
  test "$rc" = 10
)
```

## Optional mid-turn observation

Run `bash tools/worker-image/test-stand-in-midturn` locally with Bash, jq and
GNU timeout. This rechecks the immediate fixture and compares its validation
with the opt-in variant. The local test observes stdout, without a board.

For a separate disposable image use the build recipe above with both
`stand-in` and `stand-in-midturn` in the context, target `stand-in-midturn`
and a distinct tag `localhost/wtibot-worker-stand-in-midturn`. Keep the same
synthetic input and UUID, no mounts or credentials and networking disabled.
Do not substitute this target into #11, whose staging host requires one line.

After computing 19 + 20 the fixture emits exactly
`synthetic-add progress subtotal=39`. It waits 20 seconds, adds 3, emits
`synthetic-add done result=42` and exits 10. Allow more than 20 seconds
for the turn. Rejected snapshots exit 11 without either line.

For a separately authorized observation, start the independent Workflow
reader before the turn. Check the same turn for progress while still active
at the ordinary 15-second poll, then check completion after exit. The fixture
only emits stdout. Board evidence requires a separate host-side write path
and the authorized reader. A local transcript alone cannot establish delivery.
