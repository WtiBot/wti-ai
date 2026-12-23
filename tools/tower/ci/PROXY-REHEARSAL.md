# Disposable proxy staging rehearsal

Run as a normal user on a Linux staging machine with Bash, coreutils, bubblewrap, util-linux user/network namespaces, tar and dpkg-deb. In a reviewed checkout, this one command verifies the package medium, uses the existing routed-tap renderer, stages an ephemeral Noble userspace, runs its Squid configuration parser and curl version check, and removes the entire private root. The parser runs in a new network namespace without an uplink. No network device or host firewall rule is created.

```bash
tools/tower/ci/proxy-stage-rehearsal.sh "$PROXY_TAR" "$PROXY_SHA256" "$TRIAL_TAG" \
  "$GUEST_IP" "$PROXY_PEER_IP" "$PROXY_PORT" "$PROXY_PEER_IF" "$PROXY_UPLINK_IF" \
  "$HOST_PINS" "$SITE_CIDRS" "$HOST_UPLINK_IF" "$TRANSIT_PROXY_IP" "$RETURN_MODE"
```

The medium is a read-only package payload for a disposable guest. The builder downloads the Noble/amd64 dependency closure using an empty dpkg database and APT sources signed by the Ubuntu 2018 archive primary key. It never installs packages. Supply an independently trusted Ubuntu archive keyring containing that key. The optional `PROXY_MEDIA_HTTPS_RELAY` is for a credential-free build proxy. Keep production credentials out of the staging environment. Review the outer SHA-256 independently before handing bytes to a guest. [Ubuntu archive key fingerprints](https://wiki.ubuntu.com/SecurityTeam/FAQ) · [Ubuntu Noble Squid package](https://packages.ubuntu.com/noble/squid)

```bash
tools/tower/ci/proxy-media.sh build "$UBUNTU_KEYRING" "$NEW_TAR"
tools/tower/ci/proxy-media.sh verify "$PROXY_TAR" "$PROXY_SHA256"
```

## Owner inventory gate

Use a root-controlled, reviewed copy of the scripts. The following commands read host configuration, perform trusted-host DNS lookups and use private scratch files. They emit local evidence that may disclose network details. Retain the capture privately. Verify the independently observed WAN/hairpin IPv4 /32, all local/publicly numbered management and VPN exclusions, return path, applicable interfaces and four pins before approving the digest. Review how the host firewall manager handles atomic additions and reloads during the trial. A digest binds the reviewed state; it cannot establish the router's public address or a customer's external topology.

```bash
sudo bash tools/tower/ci/proxy-inventory.sh capture "$HOST_UPLINK_IF" "$HOST_PINS" "$SITE_CIDRS" "$WAN_IP"
sudo bash tools/tower/ci/proxy-inventory.sh recheck "$HOST_UPLINK_IF" "$HOST_PINS" "$SITE_CIDRS" "$WAN_IP" "$REVIEWED_SHA256"
```

Both modes refuse unaccounted legacy tables, active/unknown UFW, BPF attachments, nft flowtables, unsupported uplink traffic control, active/unknown hardware TC or L2 forwarding offload, custom policy rules, missing tools or a changed resolver pin. Unsupported hosts require separate review. The before/after evidence includes the boot ID, interfaces, routes, nft policies, registered networks/domains, listeners and protected ranges. Keep the interface indexes and handles from the full owner inventory for exact ownership checks. Review preexisting conntrack state for the intended trial /32 and recheck the prospective forwarding route after the down tap exists, as specified in [the routed-tap procedure](ROUTED-TAP.md).

## Live activation gate

Only the isolated userspace stage/teardown and read-only inventory gate are delivered here. A privileged lifecycle test still needs a fresh Noble proxy and probe guest, independently verified boot media, the published external tap and link guards applied before either guest resumes, guest-side TLS and direct-denial receipts, and interruption tests at each resource boundary. Validate that retirement removes the exact transient domains, tap, trial tables and scoped state and preserves the original domains, networks, firewall, forwarding and SSH. A config parse, synthetic inventory match or a host-side TLS receipt cannot validate this sequence. Keep Tower in its current read-only stage pending that test.
