# Tower provisioning (Ubuntu 26.10 CI host)

Two stages, each `--dry-run` by default. Read the dry run, then apply.

| Stage | Script | Author | What it does |
|---|---|---|---|
| 1 | `tower-provision.sh` | Sys | Base build tools and rootless Podman prerequisites from the Ubuntu archive. |
| 2 | `tower-stack.sh` | Dooit (draft) | `wti-bot` account (uid 1000+, locked, nologin, no supplementary groups), its subuid/subgid range, linger, a rootless Podman report; JDK 17 (and JDK 8 if the archive has it); Prometheus + node exporter (+ cAdvisor if available) on 127.0.0.1 only; any failure stops and disables the metrics units. |

```bash
bash ./tower-provision.sh                # stage 1 dry run
sudo bash ./tower-provision.sh --apply
bash ./tower-stack.sh                    # stage 2 dry run
sudo bash ./tower-stack.sh --apply
```

Both refuse a live USB or memory-backed root, add no third-party repositories, simulate
installs first, and stop if a package plan would upgrade or remove anything. Stage 2 skips
anything already done, so it can be re-run.

Later stages, not scripted yet: Tailscale (optional), the Watcher (history #69), the
`wtibot-launch` install (wti-ai #1, not yet approved), the Android SDK if Droid builds move here.
