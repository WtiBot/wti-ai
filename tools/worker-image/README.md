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
