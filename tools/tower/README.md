# Tower provisioning (Ubuntu 26.10 CI host)

Two stages, each `--dry-run` by default. Read the dry run, then apply.

| Stage | Script | Author | What it does |
|---|---|---|---|
| 1 | `tower-provision.sh` | Sys | Base build tools and rootless Podman prerequisites from the Ubuntu archive. |
| 2 | `tower-stack.sh` | Dooit (draft) | `wti-bot` account (uid 1000+, locked, nologin, no supplementary groups), its subuid/subgid range (refusing unsafe or overlapping ones), linger, a rootless Podman report; full Eclipse Temurin JDKs 8, 17 and 25 (21 with `--with-jdk21`) from the Adoptium repo, every tool registered with update-alternatives and Temurin 17 set as the default java (other JDKs, such as Ubuntu's OpenJDK 25 from stage 1, stay installed); Prometheus + node exporter (+ cAdvisor if available) on 127.0.0.1 only; any failure stops and disables the metrics units. |

```bash
bash ./tower-provision.sh                # stage 1 dry run
sudo bash ./tower-provision.sh --apply
bash ./tower-stack.sh                    # stage 2 dry run
sudo bash ./tower-stack.sh --apply
# optional: the wti-ci login for CI over SSH, with one public key allowed from one address
bash ./tower-stack.sh --accounts-only --ci-ssh-public-key ci.pub --ci-ssh-allow-from ADDRESS
sudo bash ./tower-stack.sh --apply --accounts-only --ci-ssh-public-key ci.pub --ci-ssh-allow-from ADDRESS
```

Both refuse a live USB or memory-backed root, simulate installs first (stage 2 can simulate the Temurin JDKs only during --apply, after adding the repo), and stop if a package plan would upgrade or remove anything. Stage 2 skips
anything already done, so it can be re-run.

The one third-party repository is Adoptium (Eclipse Temurin), approved by James on Dec 23 for
full JDKs. Its signing key is pinned by fingerprint in `tower-stack.sh`; check the pin against
https://adoptium.net/installation/linux/ before the first `--apply`. A mismatch adds nothing and
stops. Temurin doesn't bundle JavaFX.

**CI over SSH (James, Dec 23):** `wti-ci` is a normal account (own group only, password locked,
bash) created only when a key is given. Its one key is installed as
`from="ADDRESS",restrict ...`: remote commands from that address only, no interactive terminal,
no port/agent/X11 forwarding. ADDRESS is one IPv4 or IPv6 address or network (IPv4 /8-/32,
IPv6 /16-/128, no host bits past the prefix), checked with python3's `ipaddress`. The address and key are supplied at run time and never stored in
this repo. `wti-bot` gets no SSH. Existing keys are kept; the same key already present with other
options stops the script. `--accounts-only` does the account steps without packages or services.

Later stages, not scripted yet: Tailscale (optional), the Watcher (history #69), the
`wtibot-launch` install (wti-ai #1, not yet approved), the Android SDK if Droid builds move here.

## Accounts and worker runtime only

Keep `tower-stack.sh` and the executable `worker-runtime.sh` together at the same reviewed revision. Run the base provisioning first. Use an administrator-controlled copy for sudo. The worker is the existing stage-two service-account role; the optional CI login is separate. These invocations skip APT refresh, JDKs and metrics.

From a clean install, supply the client **public** key file and the one permitted address or prefix:

```bash
sudo bash ./tower-stack.sh --dry-run --worker-runtime \
  --ci-ssh-public-key "$CI_PUBLIC_KEY_FILE" --ci-ssh-allow-from "$CI_SOURCE"
sudo bash ./tower-stack.sh --apply --worker-runtime \
  --ci-ssh-public-key "$CI_PUBLIC_KEY_FILE" --ci-ssh-allow-from "$CI_SOURCE"
```

The apply path enables worker linger, starts its user manager if needed and requires a successful worker D-Bus and local rootless Podman report with cgroup v2 and the systemd cgroup manager. Runtime modes require administrator access for complete checks of local accounts, locked passwords and protected key files. The worker probe itself runs under the worker UID, from `/`, with a clean environment and its own home/runtime directory.

On an existing install, omit **both** CI flags to leave the CI login outside the operation. For example, `sudo bash ./tower-stack.sh --check-worker-runtime` audits the worker only. `sudo bash ./tower-stack.sh --worker-runtime --apply` prepares or verifies the worker only. With both CI flags, existing accounts must match the expected private group, UID, shell, home and lock state, and an existing CI login must have the exact requested restricted key line. An extra supplementary group or an equivalent key written with reordered options requires operator review. There is no group removal, key rewrite, SSH daemon change or firewall action. Do not loosen an existing authorization merely to satisfy the checker. The inherited key/source validation uses Python's isolated standard-library IP parser; the new diagnostic and smoke paths are Bash.

### Standalone diagnostic

```bash
sudo bash ./worker-runtime.sh --check "$WORKER_LOGIN"
sudo bash ./worker-runtime.sh --verify-local "$WORKER_LOGIN"
```

The first command is an audit. It checks the user manager, session bus and cgroup filesystem and queries **an already-active** user Podman API. If the API is inactive or unavailable, exit **3** reports incomplete Podman evidence. Do not enable that API just for the audit. The second command runs local Podman info, which can initialize the worker's private store; it is the one-shot probe used on apply. Either command may also be run directly as the selected worker. Exit **0** means every requested check succeeded, **1** indicates a failed check or command (external tools may return other nonzero statuses), and **2** indicates invalid usage.

### Disposable start/stop proof

Choose a trusted image already present in the worker's local image store that contains `/bin/sh` and `sleep`. Supply its full immutable **local image ID** (`sha256:` plus 64 lowercase hex digits).

```bash
sudo bash ./worker-runtime.sh --smoke "$WORKER_LOGIN" "$LOCAL_IMAGE_ID"
```

The smoke uses local Podman, verifies identity and cgroup settings, creates a uniquely labeled container with pulling disabled, and checks its mounts, network mode and privilege before starting it. It runs non-root with a read-only root filesystem, no supplied credentials, no host bind or named volume, and no external network. It checks running, stops the container, requires a clean exit, removes only its own full container ID after checking the label, and verifies absence even on failure or cancellation. A surviving container or unavailable engine makes cleanup unverified and the command fails. An uncatchable process kill or host power loss can leave a container for manual identification by its recorded name and label. No runner enrollment or persistent Podman service is needed.

Offline regression suite (Linux, Bash, bubblewrap, OpenSSH client, and the existing key validator's Python dependency): `bash tools/tower/test-worker-runtime.sh`. It exercises the shipped entry points with disposable test users, synthetic keys and fake systemd/Podman commands.
