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

## Egress review for the private synthetic job

**Hold deployment of the rendered proxy.** Its `.blob.core.windows.net` ACL permits any Azure storage tenant. Its `.actions.githubusercontent.com` ACL permits the full Actions service suffix. The isolated network XML also creates a Linux bridge; a literal ban on all bridging requires a separately reviewed point-to-point link. Neither the guest nor the proxy should use the libvirt default network, bridge to a physical LAN, or inherit ordinary host NAT.

| Job operation | Dependency and approval boundary |
|---|---|
| Job assignment and completion | GitHub documents `github.com`, `api.github.com` and the Actions service suffix. Approve exact control-plane FQDNs supported by evidence for this job and their validated DNS results. Endpoint rotation can block a tightly scoped run. |
| Download action and check out source | The candidate pins `actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683` (v4.2.2, Node 20). Allow the required action distribution endpoint `codeload.github.com` and GitHub HTTPS for the private SHA checkout. Confirm action and workflow blobs at the approved private ref before any live trial. `fetch-depth: 1`, sparse paths and `persist-credentials: false` still require a temporary read token. |
| Upload normal job logs | GitHub lists `results-receiver.actions.githubusercontent.com` and Azure Blob storage. Absence of explicit artifact, cache or summary steps does not eliminate log traffic. An exact independently approved storage FQDN, with a defined lifetime, must be available before allowing a blob destination. Record hostnames only. If the necessary name cannot be established or changes, leave the job blocked. |
| Build and runner update | The offline build uses preloaded bytes. Leave registries, Ubuntu mirrors, package services, OIDC and runner-update hosts denied. An unsupported pinned runner or unexpected redirect requires new review. |

GitHub's endpoints and CNAME targets can change. Its published endpoint classes do not identify the per-run storage account. A CONNECT allowlist authorizes a host and port, not a repository, URL path, TLS tenant or read-only operation. Shared GitHub hosts still require trusted code, a single reviewed manual commit, exclusive authorized writers/runners, `contents: read` and no job secrets or elevated token permissions. The future owner-side JIT credential belongs outside the job and build environment. Lower-case runner proxy variables must point to the single peer; review Git and Node proxy behavior independently. [GitHub endpoint classes](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#accessible-domains-by-function) · [GitHub proxy configuration](https://docs.github.com/en/actions/how-tos/manage-runners/use-proxy-servers) · [Pinned checkout manifest](https://github.com/actions/checkout/blob/11bd71901bbe5b1630ceea73d27597364c9af683/action.yml)

**Acceptance before enrollment** requires independent enforcement on the proxy uplink plus evidence on both peers:

1. Inspect guest and proxy `ip -br address`, `ip -4 route show table all` and `ip -6 route show table all`. The guest may reach only its literal proxy address/port, via a dedicated link. Verify the host has no reachable address or management service on that link. Record counters at the enforcing firewall. The current draft alone supplies no approved upstream.
2. From the guest, attempt a direct TLS connection to an operator-controlled public canary with proxies disabled. Attempt UDP and TCP DNS to an operator-controlled resolver; all must be denied. DNS should occur only at the proxy through its designated resolver. Check A, AAAA and CNAME chains; deny private, link-local, loopback, reserved, home/public hairpin, tailnet, metadata and other guest ranges at connection time. Test controlled private and IPv6 canaries; use route inspection and drop counters for real management/metadata addresses. Include IPv4-mapped IPv6 and IPv6 link-local addresses. A failed ping or an empty default route alone is insufficient.
3. Through the single approved proxy, test TLS name and certificate validation to each approved exact hostname on port 443. An HTTP 401/404 can establish transport only. Require explicit proxy denial for an unapproved GitHub service, unrelated public name, other blob account, numeric IPv4/IPv6 literals and alternate ports. Confirm forbidden attempts cannot leave the uplink; verify direct IPv6 bypass is blocked even when DNS supplies an AAAA answer.
4. Record time, exact approved hostname, allowed/denied outcome and byte/packet counters only. The draft disables Squid access logging, so counters alone cannot identify a required storage hostname. Any later diagnostic logging must exclude authorization headers, tokens, JIT data and signed URL paths/query strings. A live tenanted job/log upload would require separate owner action; transport tests alone cannot establish it.

## Render the link before selecting an uplink

The runner guest's **only** peer is an independent disposable proxy VM on a dedicated libvirt L2 segment. The proxy has its own separately approved upstream path. Supply an unused eight-hex-digit tag, two unused distinct 10/8 IPv4 addresses and an unprivileged port. Coordinate addresses and link names with the controller. The script writes a new directory and performs no network operation.

```bash
./proxy-link.sh review-link "$TRIAL_TAG" "$GUEST_IP" "$PROXY_IP" "$PROXY_PORT"
cat review-link/network.xml review-link/link.nft review-link/squid.conf
sudo nft --check -f review-link/link.nft
# On a disposable proxy with Squid 5–7, parse the rendered rules:
squid -k parse -f "$PWD/review-link/squid.conf"
```

**Owner decision before attaching anything:** identify the disposable proxy's independently filtered upstream interface/network. Require external enforcement that rejects host, LAN (including any publicly addressed local networks and the home's public IP), other guests, tailnet and metadata destinations over both IP families. Proxy-side DNS may use only the intended resolver; its clock needs a trusted time source. Allow its external connections only as required for HTTPS to the GitHub endpoint classes below. Keep packet forwarding disabled in the proxy VM; guest traffic terminates at Squid. If no such upstream is available, stop here. Tower's active `default` is outside this design.

Only after the egress review above is satisfied and a revised policy is approved, on the controller ensure **all** generated network, bridge, tap and table names are unused and the guest and proxy are stopped or paused. Install the unique bridge nft table first, then create only the transient network:

```bash
sudo nft -f review-link/link.nft
sudo virsh -c qemu:///system net-create review-link/network.xml
```

Use the generated NIC XML when defining the paused guests. Leave all other guest NICs absent. Inspect actual tap names, MACs, bridge membership (only the two approved ports), zero host addresses/routes on the bridge, and live nft rules before resuming either VM. If host IPv6 autoconfiguration has supplied a link-local address, disable IPv6 on **only this bridge**, verify its absence, or stop. Network XML supplies no host gateway, NAT, forwarding, DNS or DHCP. Bridge input and output for the trial taps are dropped. The only permitted bridge forwarding is the pinned guest-to-proxy TCP tuple and its established replies. ARP, direct DNS, IPv6 and unsolicited incoming traffic are dropped. Run the peer address scripts as each guest's administrator with the corresponding local interface name. They check the MAC and set one /32 route and one permanent neighbor. No guest default route is needed. Start Squid only on the specified private proxy address with the reviewed standalone config and the separate upstream controls in force. Do not use the management host as proxy.

Inside the guest verify only loopback and the approved NIC, a single peer route, no v4/v6 default, no usable IPv6 egress and failure to route to an operator-controlled LAN/metadata test destination. Check counters on the controller. For a controlled live proof:

```bash
proxy="http://$PROXY_IP:$PROXY_PORT"
curl --noproxy '' --proxy "$proxy" --connect-timeout 5 -fsS -o /dev/null https://api.github.com/
# The denied CONNECT itself must return 403 from Squid.
code=$(curl --noproxy '' --proxy "$proxy" --connect-timeout 5 -sS -o /dev/null \
  -w '%{http_connect}' https://example.org/ || :)
test "$code" = 403
```

Expect successful TLS validation for the allowed request. No TLS interception is configured. Verify a direct public connection fails with proxies disabled and that the proxy itself cannot reach blocked destinations. A parsing test or single successful HTTPS request does not establish isolation. Store lower-case `https_proxy` and `http_proxy` for the future runner process, and keep bypass limited to localhost. The runner still needs GitHub control, checkout/action downloads and logs. Squid permits CONNECT to port 443 for the documented essential, action archive and log domain classes. Shared Actions/blob domains are broader than a repository boundary. Runner update domains are outside this policy: if the exact hosted runner has become unsupported or demands an update, stop and review a new pin. Never widen the list automatically.

When finished, stop/detach the two trial guests, destroy only the generated transient network, verify it is absent, then delete only the generated table (`nft delete table bridge trial_<tag>`). Check the original default network state, storage and controller listener inventory. Continue with ONE-JOB.md only after the offline and egress receipts exist.

[GitHub runner endpoints](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) · [GitHub runner proxy configuration](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/use-proxy-servers) · [GitHub release assets](https://docs.github.com/en/rest/releases/assets) · [libvirt isolated networks](https://libvirt.org/formatnetwork.html) · [Squid ACLs](https://www.squid-cache.org/Doc/config/acl/) · [nftables](https://netfilter.org/projects/nftables/manpage.html)
