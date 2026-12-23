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
- RUNNER gets the validated snapshot on stdin before the model can run; the environment contains no host credentials. Treat snapshot text as data. The host gets `clock-out WORKER RUN TURN REVISION EXIT_CODE` when the bounded runner returns or is terminated by its deadline. Unconfirmed close is a visible block (exit 76, distinct from the pre-run refusal 75). A TERM/INT/HUP sent to the gate is forwarded to the runner, and the gate still clocks the turn out with the runner's exit status. Host-side leases/recovery must cover host crashes; this script does not run a heartbeat or infer completion from a worker report.
- Optional REPORTER receives TURN as argument and one concise observation line on stdin, independent of admission and lastSeen. A per-turn operation ID enables exact retry on the existing Log tool. Logging failure does not admit or undo a turn. A reporter must never broaden the worker's scope. Like the runner, it starts with an empty environment (PATH and LC_ALL only) and no descriptor above 2, so it finds its own reporter-only credential and sees nothing of the host's.

The isolated Spock tests prove an A-to-B revision change with the revoked task and old message excluded, stale/missing/foreign input blocked without execution or lastSeen, admission and lifecycle/report failures kept distinct, host environment/extra FD not passed, and bounded runner deadlines. Run `gradle -p tools/worker-turn test` (the scripts are test inputs, so changing one reruns the specs). The specs are `net.wti.ai.worker.WorkerTurnCheckInSpec` (the gate), `net.wti.ai.worker.WtibotLaunchSpec` (a copy of the launcher with only its `root` and `trusted_uid` lines rewritten, against a fake HOST and gate: registrar states, signal forwarding including a stop that lands before check-in starts, and the 79 blocks) and `net.wti.ai.worker.ContainerRunnerSpec` (a copy of container-runner rewritten the same way, against a fake podman: a stop before the container starts, while its client starts, while it runs, and with podman stuck (74), plus 65 for a snapshot without the run's quest, 70, 73 and a symlinked lock); their fake host, gate, runner, reporter and podman scripts are plain files under `src/test/resources/net/wti/ai/worker/fixtures/`. An optional test with `WTI_TEST_LOG_MCP` set to the absolute path of an already verified local Log MCP runner uses a fake transport exclusively: no live server or grant. Production still needs a separately reviewed host implementation with a verified own-assignment/inbox read, atomic admission and isolation. Do not install or use the fixtures as a production launcher.

## wtibot-launch (DRAFT, WORKER-STATUS-01 01.8)

James, Dec 23 09:36Z: "I am willing to `sudo -u wti-bot /usr/bin/wtibot-launch` as needed - preferably something that mounts the wtibot (or other creds as needed) into the container, along w/ their workspace already mounted into the container".

- `wtibot-launch AGENT QUEST` runs as `wti-bot`. It reads `/etc/wtibot/workers/AGENT.conf` (root-owned, parsed, never sourced), asks HOST for the current revision, and runs up to MAX_TURNS turns through `check-in`. It stops on done (10), blocked (11), a refused check-in (75), an unconfirmed clock-out after an admitted turn ended (76), an uncertain admission (77: no reply or a bad receipt, so the host may have admitted the turn), an unconfirmed clock-out with the container not confirmed stopped (78) or any other exit; the code comments in `wtibot-launch` list who produces each code. `container-runner` passes only the worker's 0, 10 and 11 through and reports any other container exit as 70, so a worker can never return a code that reads as a refusal. Stopping the launcher forwards TERM through check-in to the runner, which stops the container by name and confirms it is gone (exit 143), or exits 74 if it can't confirm that; the turn is still clocked out, and a later launch refuses (73) while that container still runs. AGENT is `a-z 0-9 . _ -` (no colon), at most 100 characters. It writes `/var/lib/wtibot/registrar/AGENT.json` (state, quest, run, turn, time) for the app's live registrar (01.9). If the previous launch left a turn the host may not know the outcome of (still checking in, interrupted, admission or clock-out unconfirmed, or a container not confirmed stopped), the record carries it as `unresolved`, and every later launch of that agent refuses (79) until the operator has reconciled that exact turn with the host, written its id as root to `/var/lib/wtibot/locks/AGENT.accept` (`echo TURN | sudo tee /var/lib/wtibot/locks/AGENT.accept`), and reruns with `--accept-unresolved TURN`. The flag alone is not enough, since anything running as wti-bot could pass it. A registrar record that exists but is not one readable JSON object (truncated, malformed, a symlink) also refuses (79), since it may have been the only evidence of an admitted turn; the operator reconciles with the host and moves it aside. The worker's original container exit code (when the runner reports 70) is on the runner's stderr, not in the registrar.
- `container-runner` is the gate's RUNNER. It reads `workerId` and `turnId` from the admitted snapshot and starts the worker's IMAGE under rootless podman, with only `/var/lib/wtibot/creds/AGENT` mounted read-only and `/var/lib/wtibot/work/AGENT` read-write. It drops all capabilities and sets no-new-privileges, a read-only root, and pid, memory and CPU limits. The snapshot goes to the worker on stdin.
- **Worker images (DRAFT, `image/`):** `wtibot-worker-claude` and `wtibot-worker-codex`, one per agent CLI as James asked (Dec 23), built from one `Containerfile` (`--target claude` or `--target codex`) on a shared base: Ubuntu 26.04 pinned by digest, Temurin 17 (or, for test builds only, Ubuntu's OpenJDK 17 with `--build-arg JDK=ubuntu`) from Adoptium's signed repo (key fingerprint pinned, fails closed; still to be checked by Sys), Node pinned by SHA-256, each CLI pinned by its own `package-lock.json` (sha512 integrity, `npm ci`, install scripts off), git, jq, ripgrep and tini. The entry point `wtibot-worker` checks the snapshot is this worker's admitted turn, puts the CLI's state in the `/tmp` tmpfs, reads the worker's own key or login file from the read-only `/run/wtibot/creds`, prompts with the baked-in worker laws (#64) and the snapshot as quoted data, and maps the one result word the agent writes to `$WTIBOT_RESULT` (`turn-done` 0, `quest-done` 10, `blocked` 11; none or any other word is 11; a failed CLI exits 1, which the runner reports as 70). Credential files: `anthropic-api-key` or `claude-credentials.json` (Claude), `openai-api-key` or `codex-auth.json` (Codex). Each image's future egress allowlist should hold only its own provider's API hosts. The worker's own output (transcript and tool output) never reaches check-in or the launcher: the runner writes it to `/var/lib/wtibot/runs/RUN.TURN.log` (created exclusively, trimmed to its last 4 MiB), and each image records its resolved apt packages in `/usr/share/wtibot/packages.txt`, since Ubuntu's and Adoptium's repositories are signed but move. `image/smoke-test.sh IMAGE`, run as the launch account, checks a built image with the runner's own flags and a stand-in CLI (result words, a foreign snapshot refused, the worker's uid, nothing left behind). Both CLIs run without their own approval prompts, so the container (no capabilities, no new privileges, read-only root, wti-bot's uid, no network until the egress proxy) is the only boundary: anything the agent can read, its API credential included, can leave through whatever the egress proxy allows, so keys should be per-worker and limited.
- **Not built yet (Sys):** the HOST adapter (`revision`, `snapshot`, `admit`, `clock-out` against the Blaze Engineering assignments and inbox) and the Engineering-only `log-mcp` REPORTER seat.

Example `/etc/wtibot/workers/AGENT.conf`:

```
CHECKIN=/usr/lib/wtibot/check-in
HOST=/usr/lib/wtibot/host
RUNNER=/usr/lib/wtibot/container-runner
REPORTER=/usr/lib/wtibot/reporter-AGENT
IMAGE=localhost/wtibot-worker-claude@sha256:<64-hex digest of the reviewed image>
NETWORK=none
MAX_AGE_SECONDS=120
TURN_SECONDS=1800
MAX_TURNS=20
```

### Prepare a worker (operator, once per worker)

James prepares each worker before its first launch. Nothing in these scripts creates credentials.

- `/etc/wtibot/workers/AGENT.conf`: root-owned, 0644, settings as above.
- `/var/lib/wtibot/creds/AGENT/`: `wti-bot` 0700, created by the operator inside the root-owned `/var/lib/wtibot/creds` (so wti-bot can't swap it for a link; the runner checks this). Only that worker's least-privilege secrets: its Engineering-only `log-mcp` reporter seat and, if needed, a repo-scoped token. Never a general-purpose GitHub credential.
- `/var/lib/wtibot/work/AGENT/`: `wti-bot` 0700, inside the root-owned `/var/lib/wtibot/work`. The worker's checkout for its quest.
- `/var/lib/wtibot/locks/AGENT.launch.lock` and `/var/lib/wtibot/locks/AGENT.runner.lock`: empty, root-owned 0644, in the root-owned `locks` folder: `sudo install -o root -g root -m 0644 /dev/null /var/lib/wtibot/locks/AGENT.launch.lock` (and the same for `.runner.lock`). The launcher and runner open them read-only and lock them, so wti-bot can't swap either for a link or a second lock; without them, both refuse (64).

### Install (not yet approved: wait for Sys's review and the HOST adapter)

James runs `sudo -u wti-bot` himself, so no sudoers change is needed.

```
sudo install -d -o root -g root -m 0755 /usr/lib/wtibot /etc/wtibot /etc/wtibot/workers
sudo install -o root -g root -m 0755 tools/worker-turn/wtibot-launch /usr/bin/wtibot-launch
sudo install -o root -g root -m 0755 tools/worker-turn/check-in tools/worker-turn/container-runner /usr/lib/wtibot/
sudo install -d -o root -g root -m 0755 /var/lib/wtibot /var/lib/wtibot/creds /var/lib/wtibot/work /var/lib/wtibot/locks
sudo install -d -o wti-bot -g wti-bot -m 0755 /var/lib/wtibot/registrar /var/lib/wtibot/runs
```

Every helper (`check-in`, `container-runner`, HOST, REPORTER) and every worker config is root-owned in root-owned directories. `wtibot-launch` and `check-in` both refuse a helper that isn't: owner root, not group/world writable, and every parent directory up to `/` root-owned and not writable. So `wti-bot` can run the helpers but can't replace them or the directory they sit in.

**Before production (live check, not yet done):** on the tower, run one turn with a digest-pinned image whose PID 1 ignores TERM, let it hit TURN_SECONDS, and confirm with `podman ps` that the container is gone before clock-out. The cloud tests use a fake podman.

Hardening from Copilot's review (#1):
- **Network:** `NETWORK` must be `none` (or omitted). A named rootless podman network can't be trusted, because it lives in wti-bot's own namespace and the launch account could create or swap one without the allowlist. James decided (Dec 23 11:51Z): standard workers get limited egress through an egress proxy that root owns, with a domain allowlist seeded from his Codex build allowlist plus both model vendors' API hosts; research goes through a separate trusted researcher agent (Guru). The proxy is a later tower stage (history WORKER-STATUS-01 01.13/01.14); until it exists, workers run with no network. One container per worker at a time: the runner holds its worker's root-owned lock in `/var/lib/wtibot/locks/` from its check until the container ends.
- **One live container per agent:** before every admission the launcher asks podman (a protected install) whether a container for this agent is still running and refuses (73) with nothing admitted if so. A 73 that still comes from the runner after admission is recorded as unresolved. After its client exits, the runner confirms the container is gone and stops it if not (74 if that can't be confirmed).
- **State folders:** `registrar` and `runs` must already exist as real folders owned by wti-bot and writable by nobody else, inside root-owned parents; the launcher refuses (64) otherwise and never creates them. Quest bindings are created fresh (noclobber). A turn that ends uncertain (74, 76, 77, 78) or interrupted is written as `unresolved` in the same record.
- **Account boundary (James, Dec 23 12:56Z):** every worker's credentials, workspace and run files are owned by the one `wti-bot` account, so a process running as `wti-bot` outside a container could read them or start a run with another quest. James decided to trust `wti-bot` for now ("I think we just trust wti-bot for now"). What holds today is that a worker inside its container sees only its own credentials (read-only) and workspace. The follow-up is one Unix account per seat, with worker types and named workers, so the filesystem enforces it: history WORKER-SEATS-01 (life-quest-history #72).
- **Inbox:** the worker sees its whole inbox (`messages`), not only its quest's mail. James decided this (Dec 23 10:54Z: "I'm ok w/ the agent seeing the whole inbox ; there should never be secrets in inbox anyway"). Assignments and waits are still limited to the run's quest.
- **Image:** `IMAGE` must be pinned by `@sha256:` digest, and the runner uses `--pull=never`.
- **One launch per agent:** `wtibot-launch` holds an exclusive lock per agent for the whole launch, and each run ID carries a random suffix.
- **No test hooks in shipped scripts:** only root is trusted, and no environment variable relocates or relaxes the launcher or gate. Tests run copies with their trusted-uid and root lines rewritten.
- **Quest binding:** the launcher writes the requested quest for the run to `/var/lib/wtibot/runs/RUN.quest`. The runner refuses a turn whose snapshot doesn't assign that quest (exit 65), and gives the worker only that quest. Rootless podman for `wti-bot` may also need subuid/subgid entries and a runtime directory; Sys verifies that on jxn-msi before James installs.

Undo removes only the installed programs. It never deletes worker configs, credentials, workspaces or registrar state:

```
sudo rm -f /usr/bin/wtibot-launch /usr/lib/wtibot/check-in /usr/lib/wtibot/container-runner
```

Smoke-tested in the cloud with a fake HOST and gate, using a copy of the launcher whose `root=''` line points at a temp tree (the shipped script has no environment override): done after 3 turns, refused check-in gives `blocked` with nothing run, missing revision gives `blocked` with nothing run, and running without `wti-bot` is refused. Not run on jxn-msi or with podman.
