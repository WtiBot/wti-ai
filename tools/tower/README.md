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
