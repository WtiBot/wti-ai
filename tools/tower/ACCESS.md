# Bootstrap and check a restricted SSH login

Use this checklist from an operator-controlled console and a separate client. Choose the SSH host, TCP port, login name, client key paths, permitted source, interface and destination according to the deployment. Keep their values outside this repository.

## Bootstrap on the installed system

Obtain the stage-one script URL at the reviewed immutable commit and its expected SHA-256 through a trusted channel. Supply these as `STAGE_ONE_URL` and `STAGE_ONE_SHA256`. On a fresh image that lacks a downloader, use the configured Ubuntu archives to install `ca-certificates` and `curl` first. Download to a fresh private directory. Run the dry run first and inspect the package plan before the optional apply.

```bash
(
  set -eu
  umask 077
  dir=$(mktemp -d)
  trap 'rm -rf -- "$dir"' EXIT
  cd "$dir"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --output tower-provision.sh "${STAGE_ONE_URL:?set reviewed HTTPS URL}"
  [[ ${STAGE_ONE_SHA256:-} =~ ^[[:xdigit:]]{64}$ ]]
  printf '%s  tower-provision.sh\n' "$STAGE_ONE_SHA256" | sha256sum --check --strict -
  bash ./tower-provision.sh --dry-run
  # If the reviewed plan is acceptable, run the same verified file with --apply
  # here before leaving this subshell. The EXIT trap removes the temporary copy.
)
```

## Set up access from the console

Use the [stage-two server script](https://github.com/WtiBot/wti-ai/blob/0adcda05dfbc409f914c72b30cb83b332de64b6e/tools/tower/tower-stack.sh) and [its README](https://github.com/WtiBot/wti-ai/blob/0adcda05dfbc409f914c72b30cb83b332de64b6e/tools/tower/README.md) from draft PR #2. Review and verify the version before use. Its opt-in command accepts the **public** key file and the allowed source address or network. The account name comes from that server script; use the corresponding name as the client input. The private identity stays on the client.

```bash
bash "$SERVER_SCRIPT" --dry-run --accounts-only \
  --ci-ssh-public-key "$PUBLIC_KEY_FILE" --ci-ssh-allow-from "$ALLOWED_SOURCE"
```

After reviewing that plan, the server operator can use the documented `--apply` invocation. Confirm the daemon's effective listening port and local address at the console. Keep console access or an existing administration session open. Check the existing firewall policy first; do not enable or reset an unmanaged firewall as part of this test. For an already managed UFW policy, preview a rule for only the intended source, interface, destination and port:

```bash
sudo ufw --dry-run allow in on "$INTERFACE" proto tcp from "$ALLOWED_SOURCE" to "$SERVER_ADDRESS" port "$SSH_PORT"
```

If a new rule is needed, record the existing policy, review the preview, and apply just that rule. Check IPv4 and IPv6 and any pre-existing broader allows. If testing fails, use the retained console to remove only the rule added for this change. Public router forwarding is unnecessary for an approved private route.

Read the ED25519 host fingerprint from the server console or an independently trusted inventory. At the console, identify the actual ED25519 host public key for this daemon, then run `ssh-keygen -E sha256 -lf "$SERVER_HOST_PUBLIC_KEY"`. Transfer the SHA256 fingerprint through a trusted channel independent of the candidate SSH connection.

## Verify in a second session

```bash
bash tools/tower/check-ssh.sh "$SSH_HOST" "$SSH_PORT" "$SSH_LOGIN" "$CLIENT_IDENTITY" "$HOST_PIN"
```

This helper scans only the ED25519 host key, compares its fingerprint to the pin, and then uses strict host checking with a temporary known-hosts file. Multiple records, malformed keys, mismatches, login errors and unexpected replies fail the check. An agent-only key or an identity that needs an interactive passphrase is unsuitable for this batch check. The sole remote command is `id -un`. A pass establishes the pinned endpoint and authenticated login. Server-side `restrict` disables PTY and forwarding, but is not a forced command; verify the installed authorized-key options from the console before retiring the old session. The helper does not exercise arbitrary commands or assert enforcement of every server policy.

Offline entry-point tests: `bash tools/tower/test-check-ssh.sh`.
