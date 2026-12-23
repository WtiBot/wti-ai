# Stage the disposable guest

The completed no-NIC boot is a separate proof. Leave that guest offline. Its `trial` login has no admin rights. Use a fresh administrator-prepared Noble amd64 guest for the runner. The following commands obtain evidence and build media. They do not contact Tower, install a runner or register anything.

## First commands

From this directory, on the owner's trusted workstation with its existing read access, run:

```bash
set -eu
umask 077
./guest-stage.sh pins WtiBot/tower-ci-sandbox 51357291371 > hosted-pins.json.tmp
mv hosted-pins.json.tmp hosted-pins.json
jq . hosted-pins.json
```

Privately compare the returned run SHA, runner version, Gradle registry digest and local image ID with the successful hosted log. If logs expired, fields differ or the API denies access, stop and obtain that **same** receipt. Do not select a replacement version silently. No raw log or token goes onto the media.

On an ordinary user account on a trusted Ubuntu staging machine with `ubuntu-keyring`, Bash, Git, jq, curl, skopeo, apt, dpkg and xorriso, supply those approved pins:

```bash
./guest-stage.sh media hosted-pins.json "$PWD/tower-stage.iso"
```

Reserve several GiB for both scratch and ISO. Keep the printed ISO SHA-256 separately for guest verification. Staging downloads one matching official GitHub x64 runner tarball and checks its release asset digest. It copies the exact Docker Hub Gradle index and its amd64 manifest/config/layers, and checks the config ID against the hosted job. The sparse image directory is for amd64 only. The ISO also contains a Noble/amd64 package closure, package/version/architecture inventory, and per-file SHA-256s. It includes only the two public fixture scripts from the reviewed first-job commit after comparing their Git blob IDs to the hosted SHA. A difference stops staging for review. Guest OS packages come from signed Ubuntu noble, noble-updates and noble-security indexes at staging time. The hosted receipt does not attest the guest DEB versions. Preserve the ISO and hash to repeat the exact input bytes.

The staging machine needs DNS and HTTPS to GitHub's API and release/CDN endpoints, Docker Hub's registry/token/CDN endpoints and the official Ubuntu archive/security mirrors. It does not access a private image registry. Its APT config, package database, cache and package lists are disposable. Nothing is installed. A missing official runner digest, unavailable package or failed verification stops the build.

## Offline guest prerequisite

Use read-only removable media in the **fresh** guest and a known matching Noble base. Verify the ISO SHA outside the guest, then run `sha256sum --quiet -c SHA256SUMS` from the mounted media inside it. During image preparation an administrator can simulate an offline package transaction with the supplied DEBs. Review the transaction and abort on removals or downgrades. Do not grant the runner sudo or host privileges. The preparation must provide the worker account, subids, user systemd/cgroup delegation, CA roots and the runner's shared libraries. Check the exact runner's binary dependencies in the guest. Extract the verified public runner archive in a fresh worker directory only during the approved preparation.

As the non-admin guest worker, using the actual mount point:

```bash
image=$(jq -er .image "$MEDIA/artifacts.json")
want=$(jq -er .config_id "$MEDIA/artifacts.json")
skopeo --override-os linux --override-arch amd64 copy --preserve-digests \
  "dir:$MEDIA/image" "containers-storage:$image"
got=$(podman --remote=false image inspect --format '{{.ID}}' "$image")
test "${got#sha256:}" = "$want"
bash "$MEDIA/fixture/verify.sh" --image "$image"
```

Require the exact canonical reference to resolve offline and the synthetic build/removal receipt. Eject all staging/seed media before the existing `trial-check.sh vm-before` check, which expects one overlay disk. No registry service, proxy credential or private checkout is shared with a container.

## Automatic offline proof

From the root of this reviewed checkout on the KVM host, set the path and SHA-256 to the independently verified staging ISO. The host downloads a signed Noble amd64 base. The fresh guest receives two vCPUs, 4 GiB RAM, a sparse overlay of at least 20 GiB and zero NICs. Allow disk space for the base, stage copy, packages and imported image. The host also needs `isoinfo` from `genisoimage`.

```bash
sudo bash tools/tower/ci/tower-offline-boot.sh --prove "$STAGE_ISO" "$STAGE_SHA256" 1200
```

The helper prints a fresh proof UUID and storage directory. No guest login is required. It checks both files inside the generated NoCloud seed, hashes the read-only staging ISO and inspects the paused domain before resume. Inside that guest, cloud-init verifies the ISO again, installs its listed packages, and gives a locked, unprivileged local account its own rootless Podman store. That worker checks the image config ID and runs the staged synthetic checkout and Gradle build. The runner archive stays on the ISO.

Noble APT with `--no-download` needs its archive cache populated before handing files to dpkg. The guest copies only the verified ISO packages to a fresh private cache and uses empty local source and index directories. To retry a `packages` failure, run the updated helper on a fresh UUID with the same verified ISO. Earlier trial diagnostics stay in their own directory. On Noble, `bash tools/tower/ci/test-offline-apt.sh` exercises this path as an ordinary user using two synthetic packages, a local file index, and fake dpkg. The regression needs `dpkg-dev`.

The noninteractive seed masks and stops the ttyS0 login service before the proof. The guest mirrors standard output and errors to its root-only `/var/log/tower-offline-proof.log`, saves the result there, and opens ttyS0 afresh for the final marker. A missing host receipt remains a timeout. The guest log in the retained overlay is diagnostic evidence.

Require host exit zero, a JSON receipt with the printed UUID, expected ISO digest, `result=pass`, `phase=complete` and `guest_exit=0`, followed by confirmation that the proof VM is absent. Guest failure records its phase. A missing valid serial result returns 124 after the configured receipt wait. Download and seed preparation precede that wait. A host-side setup failure can stop before a guest receipt exists. The helper retains the overlay and logs for inspection.

```bash
# Use the fresh proof UUID printed by --prove.
sudo tail -n 60 "/var/lib/libvirt/images/offline-proof-$PROOF_UUID/proof.serial"
sudo cat "/var/lib/libvirt/images/offline-proof-$PROOF_UUID/receipt.json"
sudo bash tools/tower/ci/tower-offline-boot.sh --proof-cleanup "$PROOF_UUID"
```

If automatic retirement reports an error, inspect `sudo virsh -c qemu:///system dominfo "$PROOF_UUID"`. Confirm the exact name `offline-proof-$PROOF_UUID` and matching overlay before stopping that UUID and repeating cleanup. Offline controller fixtures run with `bash tools/tower/ci/test-offline-proof.sh` using Bash, jq, libxml2-utils, cloud-image-utils and genisoimage.

## Tokenless runner startup

Use the existing verified stage ISO and a fresh disposable guest. From the reviewed checkout on the KVM host:

```bash
sudo bash tools/tower/ci/tower-offline-boot.sh --prove-runner "$STAGE_ISO" "$STAGE_SHA256" 1200
```

The seed prepares the same locked `towerproof` account and user systemd session and verifies rootless Podman on cgroup v2. The worker rehashes the pinned GitHub linux-x64 archive, validates the member names, types and modes, and extracts only the runner binary tree and checkout Node executables under a fresh private directory. It checks the native ELF dependencies, loads the staged TLS, compression and Kerberos libraries in a separate process, and requires the managed runtime and ICU libraries to initialize during `Runner.Listener --version`. The version command uses an empty environment, disposable home and a 45-second timeout. Package resolution errors and missing libraries go to the guest proof log. The runner stays unconfigured.

Accept a host exit of zero, VM retirement, and a fresh `tower-offline-runner-v1` receipt with the matching UUID, ISO hash, release version, archive hash, `pass complete 0`. The host checks all six identity/result fields and both runner pins on the serial line. Cleanup uses the printed `--proof-cleanup` command. The regular `--prove` command still emits the original Gradle receipt. A separate non-root Linux release test runs with `bash tools/tower/ci/test-runner-runtime.sh /absolute/path/to/actions-runner-linux-x64-2.338.2.tar.gz` on a machine allowing private user/network namespaces. [Pinned release](https://github.com/actions/runner/releases/tag/v2.338.2) · [Version-only code path](https://github.com/actions/runner/blob/v2.338.2/src/Runner.Listener/Runner.cs)

## Restricted HTTPS for one private sandbox job

**The live job is on hold until its exact control and log destinations are independently identified.** The candidate uses the SHA-pinned checkout action `11bd71901bbe5b1630ceea73d27597364c9af683`, a private source checkout, and normal Actions job logs. The staged build and runner need no registry, release or Ubuntu mirror during the job. GitHub documents service families for these operations and warns that CNAMEs can change. [GitHub runner endpoints](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#accessible-domains-by-function) · [Pinned checkout action](https://github.com/actions/checkout/blob/11bd71901bbe5b1630ceea73d27597364c9af683/action.yml)

The supported JIT response contains runner metadata and a secret `encoded_jit_config`. Its public fields do not enumerate the job’s regional services or storage accounts. Keep the configuration opaque. The pinned runner requests a signed step-log blob URL during the job using run, job and step identifiers. A previous hostname can inform review but cannot establish the next assignment. Never record JIT data, tokens, headers or URL paths/query strings to discover an endpoint. [JIT API response](https://docs.github.com/en/rest/actions/self-hosted-runners#create-configuration-for-a-just-in-time-runner-for-a-repository) · [Pinned log client](https://github.com/actions/runner/blob/v2.338.2/src/Sdk/WebApi/WebApi/ResultsHttpClient.cs)

### Review inputs and render

Supply two owner-reviewed plain text files. Each line of `HOST_PINS` contains three whitespace-separated fields, in order: role, lowercase exact FQDN, and one canonical public IPv4 address. Each hostname occurs once. Capture the review time, DNS/CNAME evidence, approval source and expiration separately on the trusted workstation. Use one reviewed A record per hostname. Rotation or an unexpected redirect requires stopping and reviewing a new manifest. There is no DNS-based widening or automatic learning.

| Role | Required hostname |
|---|---|
| `checkout` | `github.com` |
| `api` | `api.github.com` |
| `action` | `codeload.github.com` |
| `results` | `results-receiver.actions.githubusercontent.com` |
| `control` | Independently confirmed exact control-plane host under `actions.githubusercontent.com`; supply every approved hostname separately. |
| `blob` | Independently approved exact storage account FQDN under `blob.core.windows.net`; supply each account separately. |

`PROTECTED_V4` contains one canonical site CIDR per line, including the host’s public/hairpin address as a /32 and any publicly numbered local, provider-management or peer ranges. The renderer also rejects private, loopback, tailnet, link-local/metadata and special-use IPv4 destinations. IPv6 is denied throughout. Supply real proxy interface names: the guest-facing interface and the distinct, separately controlled uplink.

```bash
bash tools/tower/ci/proxy-link.sh "$NEW_DIR" "$TRIAL_TAG" "$GUEST_IP" "$PROXY_IP" \
  "$PROXY_PORT" "$PROXY_PEER_IF" "$PROXY_UPLINK_IF" "$HOST_PINS" "$PROTECTED_V4" probe
cat "$NEW_DIR/reviewed-hosts.txt"
```

`probe` accepts exactly the four fixed roles. A control or blob entry rejects the entire probe manifest before any files are rendered. `job` requires all six roles; use a fresh output directory. The renderer makes no network requests. Generated `squid.conf` allows only CONNECT on TCP/443 from the one guest, matching the exact approved hostname and its individual IPv4 address. The static map belongs at the generated `hosts_file` path under `/etc/squid` in the disposable proxy, root-owned and readable by Squid. `proxy.nft` drops unsolicited input, forwarded packets, and all output except the exact guest replies and pinned IPv4/TCP/443 uplink tuples. It blocks DNS including the local resolver; time must already be valid. Use Squid's reviewed standalone configuration without extra includes. Keep TLS validation in the client. No TLS interception is involved.

**Scope of each firewall:** `link.nft` is for the isolated guest–proxy link on the controller. `proxy.nft` has host-wide default-drop chains and belongs **only inside the dedicated disposable proxy**. Leave the existing libvirt default and every other guest alone. The draft link is a dedicated, unrouted L2 bridge with no physical member, host addressing, forwarding, DHCP or DNS. If the owner prohibits even a private two-port bridge, stop. The proxy requires an independently filtered upstream path with no access to Tower, its LAN, tailnet, metadata, other guests or general Internet. The proxy's own firewall is one layer; root on that VM can change it. Gate the link externally before attaching any NIC, use console management, keep forwarding disabled and inventory host routes, IPv6 addresses, listeners and peer ports. Never use a default NAT uplink.

### Go/no-go for a single action

1. **Offline.** On a disposable Linux test machine with root, network namespaces, iproute2, nftables, Squid, BusyBox httpd, Bash and curl, run `bash tools/tower/ci/test-proxy-egress.sh`. It creates a fresh network/mount namespace with only loopback before adding synthetic peers. It exercises the rendered filters, CONNECT byte delivery and denial cases. Its test origin serves a known cleartext marker inside port-443 tunnels; real TLS, GitHub tenancy and site routing require separate evidence.
2. **Credential-free staging is blocked on upstream isolation.** The two generated policies cover the guest link and the disposable proxy. Neither filters traffic beyond the proxy independently of its administrator. Before attaching an uplink, identify both ends of a dedicated transit link, its external enforcement device, and its return path. Supply the owner-selected interfaces, the proxy source address, four reviewed destination pins and site exclusions. The independent device must drop by default, admit only that source to the exact approved public IPv4 addresses on TCP/443 on the designated outside interface, and admit only established replies. Exclude the site's public/hairpin and management addresses. Require evidence that neither interface exposes a management service or another L2 peer, and that there is no guest DNS, IPv6, default NAT or alternate path to host, LAN, tailnet or metadata. Validate deny counters with isolated canaries and with the proxy's own filter absent in a disposable fixture. A successful TLS request or a proxy-local ruleset cannot establish this boundary. Until the topology and enforcement are reviewed, stop at rendering. After review, a separate credential-free check can test CONNECT and normal TLS validation at the four fixed hosts without redirects or recording headers, paths or query strings.
3. **Owner decision.** Without independently supported control and blob pins, the decision is **no-go**. If exact pins are evidenced but assignment may rotate, the owner may separately accept one pinned attempt that can fail closed and lose remote logs. An unexpected destination stays denied. Retire the attempt, use redacted local receipts, and obtain fresh evidence before retry. Do not decode JIT, allow a suffix, learn denied hostnames automatically, or capture signed requests. GitHub does not promise that a narrow pinned policy will complete every job.
4. **One trusted job only.** Recheck the private repo, full SHA, checkout blob, workflows eligible to run, exclusive writers, job-scoped `contents: read`, no secrets/OIDC, and `persist-credentials: false`. CONNECT permits an encrypted tunnel to a shared endpoint, not per-repo or per-path enforcement; a shared CDN IP or approved GitHub host can serve other tenants. If that residual risk is unacceptable, stop. The owner handles any later JIT enrollment separately. Require actual source checkout, offline build, log delivery, runner retirement and external containment receipts before claiming success. [GitHub proxy settings](https://docs.github.com/en/actions/how-tos/manage-runners/use-proxy-servers)

Retire the disposable guests and remove only the identified transient trial network and controller bridge table. Verify the original network, guests and listeners against their recorded inventory.

For the independent host filter candidate, review [the four-host routed-tap procedure](ROUTED-TAP.md).
