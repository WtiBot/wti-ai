# Tower provisioning (Ubuntu 26.10 CI host)

Two stages, each `--dry-run` by default. Read the dry run, then apply.

| Stage | Script | Author | What it does |
|---|---|---|---|
| 1 | `tower-provision.sh` | Sys | Base build tools and rootless Podman prerequisites from the Ubuntu archive. |
| 2 | `tower-stack.sh` | Dooit (draft) | `wti-bot` account (uid 1000+, locked, nologin, no supplementary groups), its subuid/subgid range (refusing unsafe or overlapping ones), linger, a rootless Podman report; full Eclipse Temurin JDKs 8 and 17 (21 with `--with-jdk21`) from the Adoptium repo; Prometheus + node exporter (+ cAdvisor if available) on 127.0.0.1 only; any failure stops and disables the metrics units. |

```bash
bash ./tower-provision.sh                # stage 1 dry run
sudo bash ./tower-provision.sh --apply
bash ./tower-stack.sh                    # stage 2 dry run
sudo bash ./tower-stack.sh --apply
```

Both refuse a live USB or memory-backed root, simulate installs first, and stop if a package plan would upgrade or remove anything. Stage 2 skips
anything already done, so it can be re-run.

The one third-party repository is Adoptium (Eclipse Temurin), approved by James on Dec 23 for
full JDKs. Its signing key is pinned by fingerprint in `tower-stack.sh`; check the pin against
https://adoptium.net/installation/linux/ before the first `--apply`. A mismatch adds nothing and
stops. Temurin doesn't bundle JavaFX.

Later stages, not scripted yet: Tailscale (optional), the Watcher (history #69), the
`wtibot-launch` install (wti-ai #1, not yet approved), the Android SDK if Droid builds move here.
